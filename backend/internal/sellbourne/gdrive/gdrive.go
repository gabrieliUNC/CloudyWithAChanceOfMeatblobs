package gdrive

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"cloudy/backend/internal/meatblob"
	"cloudy/backend/internal/sellbourne"
	"golang.org/x/oauth2"
	"google.golang.org/api/drive/v3"
	"google.golang.org/api/googleapi"
)

const (
	rootFolderName    = "FLDSMDFR_CLOUD"
	blobsFolderName   = "blobs"
	backupsFolderName = "backups"
	folderMimeType    = "application/vnd.google-apps.folder"
	healthCacheTTL    = 20 * time.Second
)

var (
	_ sellbourne.BaitAndTackleStore = (*Store)(nil)

	ErrNotFound = errors.New("gdrive file not found")
)

type shardCall struct {
	done chan struct{}
	id   string
	err  error
}

type resumableMeta struct {
	Name          string            `json:"name"`
	Parents       []string          `json:"parents"`
	AppProperties map[string]string `json:"appProperties"`
}

// writeLimiter is a zero-goroutine lazy token bucket (~6 writes/sec, burst 6) to avoid idle wakeups and leaks.
type writeLimiter struct {
	mu       sync.Mutex
	tokens   float64
	maxBurst float64
	rate     float64 // tokens per second
	last     time.Time
}

func newWriteLimiter(ratePerSec, burst float64) *writeLimiter {
	return &writeLimiter{
		tokens:   burst,
		maxBurst: burst,
		rate:     ratePerSec,
		last:     time.Now(),
	}
}

func (l *writeLimiter) wait(ctx context.Context) error {
	for {
		l.mu.Lock()
		now := time.Now()
		if dt := now.Sub(l.last).Seconds(); dt > 0 {
			l.tokens = min(l.maxBurst, l.tokens+dt*l.rate)
			l.last = now
		}
		if l.tokens >= 1.0 {
			l.tokens -= 1.0
			l.mu.Unlock()
			return nil
		}
		waitDur := time.Duration(((1.0 - l.tokens) / l.rate) * float64(time.Second))
		if waitDur < 5*time.Millisecond {
			waitDur = 5 * time.Millisecond
		}
		l.mu.Unlock()

		timer := time.NewTimer(waitDur)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		}
	}
}

type Store struct {
	svc          *drive.Service
	httpClient   *http.Client
	streamClient *http.Client // OAuth-authenticated streaming client (no 30s total-body timeout) for DownloadStream
	uploadClient *http.Client // Plain non-OAuth client (90s ResponseHeaderTimeout) for self-authenticated resumable PUTs
	tokenSource  oauth2.TokenSource
	rootID       string
	blobsID      string
	backupsID    string
	sem          chan struct{}
	limiter      *writeLimiter

	mu       sync.RWMutex
	shards   map[string]string // "a3" -> Drive folderId
	inflight map[string]*shardCall

	healthMu    sync.Mutex
	healthCache sellbourne.HealthStatus
	healthAt    time.Time
}

// NewStore connects to Google Drive, ensures FLDSMDFR_CLOUD/blobs exists,
// and preloads all existing shard folder IDs into RAM.
func NewStore(ctx context.Context) (*Store, error) {
	svc, client, ts, err := spawnGlacier(ctx)
	if err != nil {
		return nil, err
	}

	uploadTr := newDriveTransport()
	uploadTr.ResponseHeaderTimeout = 90 * time.Second

	s := &Store{
		svc:          svc,
		httpClient:   client,
		streamClient: &http.Client{Transport: client.Transport}, // OAuth streaming downloads (no 30s total-body cap)
		uploadClient: &http.Client{Transport: uploadTr},         // plain transport: zero double-OAuth on resumable upload_id URIs
		tokenSource:  ts,
		sem:          make(chan struct{}, 6),
		limiter:      newWriteLimiter(6.0, 6.0),
		shards:       make(map[string]string),
		inflight:     make(map[string]*shardCall),
	}

	rootID, err := s.ensureFolder(ctx, "root", rootFolderName)
	if err != nil {
		return nil, err
	}
	s.rootID = rootID
	s.blobsID, err = s.ensureFolder(ctx, rootID, blobsFolderName)
	if err != nil {
		return nil, err
	}
	if err := s.preloadShards(ctx); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *Store) Provider() string { return "gdrive" }

func (s *Store) WaterTest(ctx context.Context) (sellbourne.HealthStatus, error) {
	s.healthMu.Lock()
	if !s.healthAt.IsZero() && time.Since(s.healthAt) < healthCacheTTL {
		cached := s.healthCache
		s.healthMu.Unlock()
		return cached, nil
	}
	s.healthMu.Unlock()

	about, err := s.svc.About.Get().Fields("storageQuota").Context(ctx).Do()
	if err != nil {
		return sellbourne.HealthStatus{}, err
	}
	status := sellbourne.HealthStatus{
		Provider:   "gdrive",
		UsedBytes:  about.StorageQuota.UsageInDrive,
		TotalBytes: about.StorageQuota.Limit,
	}
	s.healthMu.Lock()
	s.healthCache = status
	s.healthAt = time.Now()
	s.healthMu.Unlock()
	return status, nil
}

func (s *Store) ServeMealPass(ctx context.Context, sha256Hex string, sizeBytes int64, contentType string) (sellbourne.MealPass, error) {
	sha256Hex, ok := meatblob.CleanSHA256(sha256Hex)
	if !ok {
		return sellbourne.MealPass{}, meatblob.ErrInvalidSHA
	}
	if contentType == "" {
		contentType = "application/octet-stream"
	}

	shardID, err := s.shardFolder(ctx, sha256Hex[:2])
	if err != nil {
		return sellbourne.MealPass{}, err
	}

	// Initiate Google Drive resumable upload session (0 file bytes sent; dedup already checked in meatballmap).
	meta, err := json.Marshal(resumableMeta{
		Name:          sha256Hex,
		Parents:       []string{shardID},
		AppProperties: map[string]string{"sha256": sha256Hex},
	})
	if err != nil {
		return sellbourne.MealPass{}, err
	}
	loc, err := s.initResumableUpload(ctx, meta, sizeBytes, contentType)
	if err != nil {
		return sellbourne.MealPass{}, err
	}

	return sellbourne.MealPass{
		Provider:  "gdrive",
		UploadURL: loc,
	}, nil
}

func (s *Store) acquireWriteSlot(ctx context.Context) error {
	// Acquire semaphore first so ctx cancellation never wastes a pacer token.
	select {
	case s.sem <- struct{}{}:
	case <-ctx.Done():
		return ctx.Err()
	}
	if err := s.limiter.wait(ctx); err != nil {
		<-s.sem
		return err
	}
	return nil
}

func isRetryableDriveStatus(status int, body string) bool {
	return status == http.StatusTooManyRequests || status >= 500 ||
		(status == http.StatusForbidden && strings.Contains(strings.ToLower(body), "ratelimitexceeded"))
}

func isRetryableDriveTransportErr(ctx context.Context, err error) bool {
	if err == nil || ctx.Err() != nil {
		return false
	}
	var retrieveErr *oauth2.RetrieveError
	return !errors.As(err, &retrieveErr)
}

func retryDrive(ctx context.Context, maxAttempts int, op func(attempt int) (retryAfter time.Duration, retryable bool, err error)) error {
	backoff := 600 * time.Millisecond
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		retryAfter, retryable, err := op(attempt)
		if err == nil || !retryable || attempt == maxAttempts-1 {
			return err
		}
		if err := sleepWithJitter(ctx, max(backoff, retryAfter)); err != nil {
			return err
		}
		backoff *= 2
	}
	return nil
}

func (s *Store) initResumableUpload(ctx context.Context, meta []byte, sizeBytes int64, contentType string) (string, error) {
	const endpoint = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,size,sha256Checksum"
	var location string
	err := retryDrive(ctx, 5, func(_ int) (time.Duration, bool, error) {
		if err := s.acquireWriteSlot(ctx); err != nil {
			return 0, false, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(meta))
		if err != nil {
			<-s.sem
			return 0, false, err
		}
		req.Header.Set("Content-Type", "application/json; charset=UTF-8")
		req.Header.Set("X-Upload-Content-Type", contentType)
		if sizeBytes > 0 {
			req.Header.Set("X-Upload-Content-Length", strconv.FormatInt(sizeBytes, 10))
		}
		resp, err := s.httpClient.Do(req)
		<-s.sem
		if err != nil {
			return 0, isRetryableDriveTransportErr(ctx, err), err
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<10))
		loc := resp.Header.Get("Location")
		resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			if loc == "" {
				return 0, false, fmt.Errorf("drive resumable init returned empty Location header")
			}
			location = loc
			return 0, false, nil
		}
		return parseRetryAfter(resp.Header.Get("Retry-After")),
			isRetryableDriveStatus(resp.StatusCode, string(body)),
			fmt.Errorf("drive resumable init failed (%d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	})
	return location, err
}

func (s *Store) OrderUp(ctx context.Context, remoteID string) (sellbourne.Order, error) {
	if err := ctx.Err(); err != nil {
		return sellbourne.Order{}, err
	}
	tok, err := s.tokenSource.Token()
	if err != nil {
		return sellbourne.Order{}, err
	}
	return sellbourne.Order{
		Provider:    "gdrive",
		DownloadURL: fmt.Sprintf("https://www.googleapis.com/drive/v3/files/%s?alt=media", remoteID),
		Headers:     map[string]string{"Authorization": "Bearer " + tok.AccessToken},
		ExpiresAt:   tok.Expiry,
	}, nil
}

// OrderUpBatch resolves a single token and shares one read-only header map across all requested blobs.
func (s *Store) OrderUpBatch(ctx context.Context, remoteIDs map[string]string) (map[string]sellbourne.Order, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	orders := make(map[string]sellbourne.Order, len(remoteIDs))
	if len(remoteIDs) == 0 {
		return orders, nil
	}
	tok, err := s.tokenSource.Token()
	if err != nil {
		return nil, err
	}
	headers := map[string]string{"Authorization": "Bearer " + tok.AccessToken}
	for sha, remoteID := range remoteIDs {
		orders[sha] = sellbourne.Order{
			Provider:    "gdrive",
			DownloadURL: fmt.Sprintf("https://www.googleapis.com/drive/v3/files/%s?alt=media", remoteID),
			Headers:     headers,
			ExpiresAt:   tok.Expiry,
		}
	}
	return orders, nil
}



func (s *Store) preloadShards(ctx context.Context) error {
	q := fmt.Sprintf("'%s' in parents and mimeType = '%s' and trashed = false", s.blobsID, folderMimeType)
	var pageToken string
	for {
		call := s.svc.Files.List().Q(q).Fields("nextPageToken, files(id, name)").PageSize(1000).Context(ctx)
		if pageToken != "" {
			call = call.PageToken(pageToken)
		}
		res, err := call.Do()
		if err != nil {
			return err
		}
		for _, f := range res.Files {
			s.shards[f.Name] = f.Id
		}
		if res.NextPageToken == "" {
			return nil
		}
		pageToken = res.NextPageToken
	}
}

func (s *Store) shardFolder(ctx context.Context, prefix string) (string, error) {
	s.mu.RLock()
	id, ok := s.shards[prefix]
	s.mu.RUnlock()
	if ok {
		return id, nil
	}

	s.mu.Lock()
	if id, ok := s.shards[prefix]; ok {
		s.mu.Unlock()
		return id, nil
	}
	if call, ok := s.inflight[prefix]; ok {
		s.mu.Unlock()
		select {
		case <-call.done:
			return call.id, call.err
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	call := &shardCall{done: make(chan struct{})}
	s.inflight[prefix] = call
	s.mu.Unlock()

	// Create the shard folder on a detached bounded context so one cancelled caller cannot poison coalesced waiters.
	go func() {
		createCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		createdID, err := s.createFolder(createCtx, s.blobsID, prefix)

		s.mu.Lock()
		if err == nil {
			s.shards[prefix] = createdID
		}
		delete(s.inflight, prefix)
		s.mu.Unlock()
		call.id, call.err = createdID, err
		close(call.done)
	}()

	select {
	case <-call.done:
		return call.id, call.err
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (s *Store) ensureFolder(ctx context.Context, parentID, name string) (string, error) {
	q := fmt.Sprintf("name = '%s' and '%s' in parents and mimeType = '%s' and trashed = false", name, parentID, folderMimeType)
	res, err := s.svc.Files.List().Q(q).Fields("files(id)").PageSize(1).Context(ctx).Do()
	if err != nil {
		return "", err
	}
	if len(res.Files) > 0 {
		return res.Files[0].Id, nil
	}
	return s.createFolder(ctx, parentID, name)
}

func (s *Store) createFolder(ctx context.Context, parentID, name string) (string, error) {
	var createdID string
	err := retryDrive(ctx, 5, func(_ int) (time.Duration, bool, error) {
		if err := s.acquireWriteSlot(ctx); err != nil {
			return 0, false, err
		}
		f, err := s.svc.Files.Create(&drive.File{
			Name:     name,
			MimeType: folderMimeType,
			Parents:  []string{parentID},
		}).Fields("id").Context(ctx).Do()
		<-s.sem
		if err == nil {
			createdID = f.Id
			return 0, false, nil
		}
		var gerr *googleapi.Error
		if errors.As(err, &gerr) {
			return parseRetryAfter(gerr.Header.Get("Retry-After")),
				isRetryableDriveStatus(gerr.Code, gerr.Message),
				err
		}
		return 0, isRetryableDriveTransportErr(ctx, err), err
	})
	return createdID, err
}

func parseRetryAfter(raw string) time.Duration {
	if raw == "" {
		return 0
	}
	if secs, err := strconv.Atoi(strings.TrimSpace(raw)); err == nil && secs > 0 {
		return min(time.Duration(secs)*time.Second, 15*time.Second)
	}
	return 0
}

func sleepWithJitter(ctx context.Context, base time.Duration) error {
	jitter := time.Duration(rand.Int64N(int64(max(base/3, time.Millisecond))))
	timer := time.NewTimer(base + jitter)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// UploadStream uploads a blob into Google Drive using resilient 16 MB Content-Range resumable chunks
// (exact multiple of Drive's 256 KB requirement), plain non-OAuth uploadClient, 0-byte support,
// transient 429/5xx retries, and end-to-end sha256Checksum verification.
func (s *Store) UploadStream(ctx context.Context, sha256Hex string, sizeBytes int64, contentType string, body io.Reader) (string, error) {
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	sha256Hex, ok := meatblob.CleanSHA256(sha256Hex)
	if !ok {
		return "", meatblob.ErrInvalidSHA
	}
	pass, err := s.ServeMealPass(ctx, sha256Hex, sizeBytes, contentType)
	if err != nil {
		return "", err
	}
	if pass.Existing != nil {
		return pass.Existing.Id, nil
	}
	if pass.UploadURL == "" {
		return "", fmt.Errorf("empty upload url from gdrive")
	}

	if sizeBytes == 0 {
		return s.putResumableChunkWithRetry(ctx, pass.UploadURL, sha256Hex, contentType, 0, 0, nil)
	}

	const chunkBytes = 16 << 20
	bufSize := int64(chunkBytes)
	if sizeBytes > 0 && sizeBytes < bufSize {
		bufSize = sizeBytes
	}
	buf := make([]byte, bufSize)

	var offset int64
	for offset < sizeBytes {
		toRead := int64(len(buf))
		if rem := sizeBytes - offset; rem < toRead {
			toRead = rem
		}
		n, rErr := io.ReadFull(body, buf[:toRead])
		if rErr != nil && !errors.Is(rErr, io.EOF) && !errors.Is(rErr, io.ErrUnexpectedEOF) {
			return "", rErr
		}
		if n == 0 {
			return "", io.ErrUnexpectedEOF
		}
		id, err := s.putResumableChunkWithRetry(ctx, pass.UploadURL, sha256Hex, contentType, offset, sizeBytes, buf[:n])
		if err != nil {
			return "", err
		}
		offset += int64(n)
		if id != "" {
			return id, nil
		}
	}
	return "", fmt.Errorf("gdrive resumable upload finished without file id")
}

func (s *Store) putResumableChunkWithRetry(
	ctx context.Context,
	uploadURL, expectedSHA, contentType string,
	offset, totalSize int64,
	chunk []byte,
) (string, error) {
	var fileID string
	err := retryDrive(ctx, 5, func(_ int) (time.Duration, bool, error) {
		var reqBody io.Reader = http.NoBody
		if len(chunk) > 0 {
			reqBody = bytes.NewReader(chunk)
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPut, uploadURL, reqBody)
		if err != nil {
			return 0, false, err
		}
		req.Header.Set("Content-Type", contentType)
		req.ContentLength = int64(len(chunk))
		if totalSize > 0 && (offset > 0 || int64(len(chunk)) < totalSize) {
			end := offset + int64(len(chunk)) - 1
			req.Header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", offset, end, totalSize))
		}
		resp, err := s.uploadClient.Do(req)
		if err != nil {
			return 0, ctx.Err() == nil, err
		}
		respBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, 16<<10))
		resp.Body.Close()
		if readErr == nil && resp.StatusCode >= 200 && resp.StatusCode <= 299 {
			var out struct {
				ID             string `json:"id"`
				SHA256Checksum string `json:"sha256Checksum"`
			}
			if err := json.Unmarshal(respBytes, &out); err != nil || out.ID == "" {
				return 0, false, fmt.Errorf("gdrive PUT decode failed: %w (%s)", err, string(respBytes))
			}
			if out.SHA256Checksum != "" && !strings.EqualFold(out.SHA256Checksum, expectedSHA) {
				return 0, false, fmt.Errorf("gdrive sha256 mismatch: want %s got %s", expectedSHA, out.SHA256Checksum)
			}
			fileID = out.ID
			return 0, false, nil
		}
		if resp.StatusCode == http.StatusPermanentRedirect {
			return 0, false, nil
		}
		return parseRetryAfter(resp.Header.Get("Retry-After")),
			isRetryableDriveStatus(resp.StatusCode, string(respBytes)),
			fmt.Errorf("gdrive stream PUT failed (%d): %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
	})
	return fileID, err
}

// DownloadStream streams raw blob bytes from Google Drive (used by one-time hydrate-cas).
func (s *Store) DownloadStream(ctx context.Context, remoteID string) (io.ReadCloser, int64, error) {
	endpoint := fmt.Sprintf("https://www.googleapis.com/drive/v3/files/%s?alt=media", remoteID)
	var bodyOut io.ReadCloser
	var contentLen int64
	err := retryDrive(ctx, 5, func(_ int) (time.Duration, bool, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			return 0, false, err
		}
		resp, err := s.streamClient.Do(req)
		if err != nil {
			return 0, isRetryableDriveTransportErr(ctx, err), err
		}
		if resp.StatusCode >= 200 && resp.StatusCode <= 299 {
			bodyOut = resp.Body
			contentLen = resp.ContentLength
			return 0, false, nil
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
		if resp.StatusCode == http.StatusNotFound {
			return 0, false, fmt.Errorf("%w: %s", ErrNotFound, remoteID)
		}
		return parseRetryAfter(resp.Header.Get("Retry-After")),
			isRetryableDriveStatus(resp.StatusCode, string(body)),
			fmt.Errorf("gdrive download %s failed (%d): %s", remoteID, resp.StatusCode, strings.TrimSpace(string(body)))
	})
	return bodyOut, contentLen, err
}

// UploadBackupFile uploads a compressed SQLite metadata backup into FLDSMDFR_CLOUD/backups/ with retries.
func (s *Store) UploadBackupFile(ctx context.Context, filename string, r io.ReadSeeker, sizeBytes int64) error {
	s.mu.Lock()
	backupsID := s.backupsID
	s.mu.Unlock()
	if backupsID == "" {
		id, err := s.ensureFolder(ctx, s.rootID, backupsFolderName)
		if err != nil {
			return err
		}
		s.mu.Lock()
		s.backupsID = id
		s.mu.Unlock()
		backupsID = id
	}

	meta, err := json.Marshal(struct {
		Name    string   `json:"name"`
		Parents []string `json:"parents"`
	}{Name: filename, Parents: []string{backupsID}})
	if err != nil {
		return err
	}
	loc, err := s.initResumableUpload(ctx, meta, sizeBytes, "application/gzip")
	if err != nil {
		return err
	}

	return retryDrive(ctx, 4, func(_ int) (time.Duration, bool, error) {
		if _, err := r.Seek(0, io.SeekStart); err != nil {
			return 0, false, err
		}
		var reqBody io.Reader = r
		if sizeBytes == 0 {
			reqBody = http.NoBody
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPut, loc, reqBody)
		if err != nil {
			return 0, false, err
		}
		req.Header.Set("Content-Type", "application/gzip")
		req.ContentLength = sizeBytes

		resp, err := s.uploadClient.Do(req)
		if err != nil {
			return 0, ctx.Err() == nil, err
		}
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
		if resp.StatusCode >= 200 && resp.StatusCode <= 299 {
			return 0, false, nil
		}
		return parseRetryAfter(resp.Header.Get("Retry-After")),
			isRetryableDriveStatus(resp.StatusCode, string(msg)),
			fmt.Errorf("gdrive backup upload (%d): %s", resp.StatusCode, strings.TrimSpace(string(msg)))
	})
}
