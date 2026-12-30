package meatblobstore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"cloudy/backend/internal/meatblob"
	"cloudy/backend/internal/sellbourne"
)

const (
	ProviderName  = "meatblob"
	putURLExpiry  = 6 * time.Hour
	getURLExpiry  = 1 * time.Hour
	statsCacheTTL = 5 * time.Second
	errCacheTTL   = 2 * time.Second // circuit-breaker TTL on meatblobd outage (prevents stats stampede)
)

var _ sellbourne.BaitAndTackleStore = (*Store)(nil)

// Store implements sellbourne.BaitAndTackleStore backed by the meatblobd CAS dataplane process.
// MealPass and OrderUp mint HMAC-signed URLs in pure CPU (~1 us) with a singleflight stats circuit-breaker.
type Store struct {
	publicBaseURL   string
	internalBaseURL string
	secret          string
	local           *meatblob.Store // non-nil when meatblob storage runs in-process inside fldsmdfr
	httpClient      *http.Client

	statsMu    sync.Mutex
	statsCache meatblob.Stats
	statsAt    time.Time
	statsErr   error
	statsErrAt time.Time
}

// NewEmbeddedStore backs the store directly with an in-process *meatblob.Store (zero localhost proxy hop).
func NewEmbeddedStore(publicBaseURL, secret string, local *meatblob.Store) (*Store, error) {
	pub := strings.TrimRight(strings.TrimSpace(publicBaseURL), "/")
	if pub == "" || secret == "" || local == nil {
		return nil, errors.New("meatblob publicBaseURL, secret, and local store are required")
	}
	return &Store{
		publicBaseURL: pub,
		secret:        secret,
		local:         local,
	}, nil
}

func NewStore(publicBaseURL, internalBaseURL, secret string) (*Store, error) {
	pub := strings.TrimRight(strings.TrimSpace(publicBaseURL), "/")
	intl := strings.TrimRight(strings.TrimSpace(internalBaseURL), "/")
	if pub == "" || intl == "" || secret == "" {
		return nil, errors.New("meatblob publicBaseURL, internalBaseURL, and secret are required")
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.MaxIdleConnsPerHost = 16
	tr.IdleConnTimeout = 90 * time.Second

	return &Store{
		publicBaseURL:   pub,
		internalBaseURL: intl,
		secret:          secret,
		httpClient:      &http.Client{Transport: tr},
	}, nil
}

func (s *Store) Provider() string { return ProviderName }

func (s *Store) InvalidateStatsCache() {
	s.statsMu.Lock()
	s.statsAt = time.Time{}
	s.statsErr = nil
	s.statsErrAt = time.Time{}
	s.statsMu.Unlock()
}

// Stats queries /internal/stats with serialized refresh + 2s negative-cache circuit breaker to prevent stampedes.
func (s *Store) Stats(ctx context.Context, allowCached bool) (meatblob.Stats, error) {
	if s.local != nil {
		return s.local.Stats(), nil
	}
	s.statsMu.Lock()
	defer s.statsMu.Unlock()

	if allowCached {
		if !s.statsAt.IsZero() && time.Since(s.statsAt) < statsCacheTTL {
			return s.statsCache, nil
		}
		if s.statsErr != nil && time.Since(s.statsErrAt) < errCacheTTL {
			return meatblob.Stats{}, s.statsErr
		}
	}

	reqCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, s.internalBaseURL+"/internal/stats", nil)
	if err != nil {
		return meatblob.Stats{}, err
	}
	req.Header.Set(meatblob.AdminSecretHeader, s.secret)

	resp, err := s.httpClient.Do(req)
	if err != nil {
		s.statsErr = err
		s.statsErrAt = time.Now()
		return meatblob.Stats{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		apiErr := fmt.Errorf("meatblob stats HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
		s.statsErr = apiErr
		s.statsErrAt = time.Now()
		return meatblob.Stats{}, apiErr
	}
	var st meatblob.Stats
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		s.statsErr = err
		s.statsErrAt = time.Now()
		return meatblob.Stats{}, err
	}
	s.statsCache = st
	s.statsAt = time.Now()
	s.statsErr = nil
	s.statsErrAt = time.Time{}
	return st, nil
}

func (s *Store) EffectiveHeadroom(ctx context.Context) (int64, error) {
	st, err := s.Stats(ctx, true)
	if err != nil {
		return 0, err
	}
	capBytes := st.EffectiveCapBytes
	if capBytes <= 0 {
		capBytes = st.MaxBytes
	}
	return max(int64(0), capBytes-st.UsedBytes-st.ReservedBytes), nil
}

// IsHealthy returns true iff meatblobd responded cleanly within the cached stats / circuit-breaker window.
func (s *Store) IsHealthy(ctx context.Context) bool {
	_, err := s.Stats(ctx, true)
	return err == nil
}

func (s *Store) WaterTest(ctx context.Context) (sellbourne.HealthStatus, error) {
	st, err := s.Stats(ctx, true)
	if err != nil {
		return sellbourne.HealthStatus{}, err
	}
	total := st.EffectiveCapBytes
	if total <= 0 {
		total = st.MaxBytes
	}
	return sellbourne.HealthStatus{
		Provider:   ProviderName,
		UsedBytes:  st.UsedBytes,
		TotalBytes: total,
	}, nil
}

// SignMealPassDirect mints a signed upload URL without an extra Stats call (used by synchronous batch path).
func (s *Store) SignMealPassDirect(sha256Hex string, sizeBytes int64) (sellbourne.MealPass, error) {
	sha, ok := meatblob.CleanSHA256(sha256Hex)
	if !ok {
		return sellbourne.MealPass{}, meatblob.ErrInvalidSHA
	}
	exp := time.Now().Add(putURLExpiry)
	return sellbourne.MealPass{
		Provider:  ProviderName,
		UploadURL: meatblob.SignBlobURL(s.publicBaseURL, s.secret, meatblob.OpPut, sha, sizeBytes, exp),
	}, nil
}

func (s *Store) ServeMealPass(ctx context.Context, sha256Hex string, sizeBytes int64, _ string) (sellbourne.MealPass, error) {
	headroom, err := s.EffectiveHeadroom(ctx)
	if err != nil {
		return sellbourne.MealPass{}, err
	}
	if max(int64(0), sizeBytes) > headroom {
		return sellbourne.MealPass{}, meatblob.ErrQuotaExceeded
	}
	return s.SignMealPassDirect(sha256Hex, sizeBytes)
}

func (s *Store) OrderUp(ctx context.Context, remoteID string) (sellbourne.Order, error) {
	sha, ok := meatblob.CleanSHA256(remoteID)
	if !ok {
		return sellbourne.Order{}, meatblob.ErrInvalidSHA
	}
	if !s.IsHealthy(ctx) {
		return sellbourne.Order{}, errors.New("meatblobd unreachable")
	}
	exp := time.Now().Add(getURLExpiry)
	return sellbourne.Order{
		Provider:    ProviderName,
		DownloadURL: meatblob.SignBlobURL(s.publicBaseURL, s.secret, meatblob.OpGet, sha, -1, exp),
		ExpiresAt:   exp,
	}, nil
}

func (s *Store) OrderUpBatch(ctx context.Context, remoteIDs map[string]string) (map[string]sellbourne.Order, error) {
	if len(remoteIDs) == 0 {
		return map[string]sellbourne.Order{}, nil
	}
	if !s.IsHealthy(ctx) {
		return nil, errors.New("meatblobd unreachable")
	}
	orders := make(map[string]sellbourne.Order, len(remoteIDs))
	exp := time.Now().Add(getURLExpiry)
	for sha, remoteID := range remoteIDs {
		clean, ok := meatblob.CleanSHA256(remoteID)
		if !ok {
			return nil, fmt.Errorf("%w: %q", meatblob.ErrInvalidSHA, remoteID)
		}
		orders[sha] = sellbourne.Order{
			Provider:    ProviderName,
			DownloadURL: meatblob.SignBlobURL(s.publicBaseURL, s.secret, meatblob.OpGet, clean, -1, exp),
			ExpiresAt:   exp,
		}
	}
	return orders, nil
}

type localBlobReadCloser struct {
	*os.File
	once    sync.Once
	release func()
}

func (l *localBlobReadCloser) Close() error {
	err := l.File.Close()
	l.once.Do(l.release)
	return err
}

// HeadInternalBlob checks whether sha currently exists on meatblobd disk.
func (s *Store) HeadInternalBlob(ctx context.Context, sha256Hex string) (bool, int64, error) {
	if s.local != nil {
		size, exists, err := s.local.StatBlob(sha256Hex)
		return exists, size, err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodHead, s.internalBaseURL+"/internal/blobs/"+sha256Hex, nil)
	if err != nil {
		return false, 0, err
	}
	req.Header.Set(meatblob.AdminSecretHeader, s.secret)
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return false, 0, err
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return true, resp.ContentLength, nil
	}
	if resp.StatusCode == http.StatusNotFound {
		return false, 0, nil
	}
	return false, 0, fmt.Errorf("internal HEAD %s HTTP %d", sha256Hex, resp.StatusCode)
}

// OpenInternalBlob opens a local embedded blob directly for async Drive mirroring.
func (s *Store) OpenInternalBlob(ctx context.Context, sha256Hex string) (io.ReadCloser, int64, error) {
	if s.local == nil {
		return nil, 0, errors.New("embedded local meatblob store required")
	}
	f, size, release, err := s.local.OpenBlob(ctx, sha256Hex)
	if err != nil {
		return nil, 0, err
	}
	return &localBlobReadCloser{File: f, release: release}, size, nil
}

// IngestInternalBlob streams a blob over loopback HTTP into meatblobd (used by one-time hydrate-cas).
func (s *Store) IngestInternalBlob(ctx context.Context, sha256Hex string, sizeBytes int64, body io.Reader) (int64, error) {
	if s.local != nil {
		res, err := s.local.PutSingle(ctx, sha256Hex, sizeBytes, body)
		if err != nil {
			return 0, err
		}
		return res.Size, nil
	}
	u := s.internalBaseURL + "/internal/blobs/" + sha256Hex
	if sizeBytes >= 0 {
		u += "?size=" + strconv.FormatInt(sizeBytes, 10)
	}
	var reqBody io.Reader = body
	if sizeBytes == 0 {
		reqBody = http.NoBody
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, u, reqBody)
	if err != nil {
		return 0, err
	}
	if sizeBytes >= 0 {
		req.ContentLength = sizeBytes
	}
	req.Header.Set(meatblob.AdminSecretHeader, s.secret)

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		if resp.StatusCode == http.StatusInsufficientStorage {
			return 0, meatblob.ErrQuotaExceeded
		}
		return 0, fmt.Errorf("internal PUT %s HTTP %d: %s", sha256Hex, resp.StatusCode, strings.TrimSpace(string(msg)))
	}
	var out struct {
		ID   string `json:"id"`
		Size int64  `json:"size"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return sizeBytes, nil
	}
	return out.Size, nil
}

// DeleteInternalBlob deletes an already-mirrored cold blob from meatblobd when nearing the 140 GB cap.
func (s *Store) DeleteInternalBlob(ctx context.Context, sha256Hex string) error {
	if s.local != nil {
		_, _, err := s.local.DeleteBlob(sha256Hex)
		return err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodDelete, s.internalBaseURL+"/internal/blobs/"+sha256Hex, nil)
	if err != nil {
		return err
	}
	req.Header.Set(meatblob.AdminSecretHeader, s.secret)
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusNotFound {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return fmt.Errorf("internal DELETE %s HTTP %d: %s", sha256Hex, resp.StatusCode, strings.TrimSpace(string(msg)))
	}
	return nil
}
