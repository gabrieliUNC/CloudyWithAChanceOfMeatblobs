package meatblob

import (
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	minSequentialReadaheadBytes int64 = 1 << 20 // enable FADV_SEQUENTIAL for open-ended streams >= 1 MB
)

type rangeKind uint8

const (
	rangeNone rangeKind = iota
	rangePartial
	rangeUnsatisfiable
)

// Server exposes the public TLS 1.3 + HTTP/2 + HTTP/3 blob API (HMAC-signed or direct Bearer GET)
// and the loopback internal API (plaintext sendfile for fldsmdfr mirror/hydrate/stats).
type Server struct {
	store       *Store
	secret      string
	apiToken    string
	authLimiter *AuthFailLimiter

	publicMux   *http.ServeMux
	internalMux *http.ServeMux
}

func NewServer(store *Store, secret string) *Server {
	return NewServerWithAuth(store, secret, "", nil)
}

// NewServerWithAuth configures meatblob's HTTP handlers with optional direct Bearer token auth
// on GET/HEAD /blobs/{sha256} (allowing 1-RTT direct client reads without /v1/orderup).
func NewServerWithAuth(store *Store, secret, apiToken string, limiter *AuthFailLimiter) *Server {
	if limiter == nil && apiToken != "" {
		limiter = NewAuthFailLimiter()
	}
	s := &Server{
		store:       store,
		secret:      secret,
		apiToken:    apiToken,
		authLimiter: limiter,
		publicMux:   http.NewServeMux(),
		internalMux: http.NewServeMux(),
	}

	// Go 1.22+ ServeMux automatically routes HEAD to GET patterns.
	s.publicMux.HandleFunc("PUT /blobs/{sha256}", s.handlePublicPut)
	s.publicMux.HandleFunc("GET /blobs/{sha256}", s.handlePublicGet)

	s.internalMux.HandleFunc("GET /internal/stats", s.requireAdmin(s.handleInternalStats))
	s.internalMux.HandleFunc("PUT /internal/blobs/{sha256}", s.requireAdmin(s.handleInternalPut))
	s.internalMux.HandleFunc("DELETE /internal/blobs/{sha256}", s.requireAdmin(s.handleInternalDelete))

	return s
}

func (s *Server) PublicHandler() http.Handler   { return s.publicMux }
func (s *Server) InternalHandler() http.Handler { return s.internalMux }

func (s *Server) requireAdmin(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !VerifyAdminHeader(r, s.secret) {
			writeJSONErr(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		next(w, r)
	}
}

func (s *Server) handlePublicPut(w http.ResponseWriter, r *http.Request) {
	// Reject 0-RTT early data on mutating PUTs per RFC 8470.
	if r.TLS != nil && !r.TLS.HandshakeComplete {
		writeJSONErr(w, http.StatusTooEarly, "0-rtt not allowed for put")
		return
	}
	sha, ok := CleanSHA256(r.PathValue("sha256"))
	if !ok {
		writeJSONErr(w, http.StatusBadRequest, "invalid sha256")
		return
	}
	signedSize, err := VerifySignedRequest(r, s.secret, OpPut, sha, time.Now())
	if err != nil {
		if errors.Is(err, ErrExpired) {
			writeJSONErr(w, http.StatusGone, "upload url expired")
			return
		}
		writeJSONErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	doneOp := s.store.beginOp()
	defer doneOp()
	s.executePut(w, r, sha, signedSize)
}

func (s *Server) handleInternalPut(w http.ResponseWriter, r *http.Request) {
	sha, ok := CleanSHA256(r.PathValue("sha256"))
	if !ok {
		writeJSONErr(w, http.StatusBadRequest, "invalid sha256")
		return
	}
	expectedSize := r.ContentLength
	if raw := r.URL.Query().Get("size"); raw != "" {
		if v, err := strconv.ParseInt(raw, 10, 64); err == nil && v >= 0 {
			expectedSize = v
		}
	}
	s.executePut(w, r, sha, expectedSize)
}

func (s *Server) executePut(w http.ResponseWriter, r *http.Request, sha string, signedSize int64) {
	defer r.Body.Close()

	if cr := r.Header.Get("Content-Range"); cr != "" {
		start, end, total, isProbe, err := ParseContentRange(cr)
		if err != nil {
			writeJSONErr(w, http.StatusBadRequest, err.Error())
			return
		}
		if signedSize >= 0 && total != signedSize {
			writeJSONErr(w, http.StatusBadRequest, "content-range total does not match signed size")
			return
		}
		if isProbe {
			res, err := s.store.ProbeResumable(sha, total)
			if err != nil {
				s.writePutError(w, err)
				return
			}
			s.writePutResult(w, res)
			return
		}
		chunkLen := end - start + 1
		if r.ContentLength == 0 || (r.ContentLength > 0 && r.ContentLength > chunkLen) {
			writeJSONErr(w, http.StatusBadRequest, "content-length does not match content-range")
			return
		}
		res, err := s.store.PutChunk(r.Context(), sha, start, end, total, r.Body)
		if err != nil {
			s.writePutError(w, err)
			return
		}
		s.writePutResult(w, res)
		return
	}

	expectedSize := signedSize
	if expectedSize >= 0 && r.ContentLength >= 0 && r.ContentLength != expectedSize {
		writeJSONErr(w, http.StatusBadRequest, "content-length does not match signed size")
		return
	}
	if expectedSize < 0 && r.ContentLength >= 0 {
		expectedSize = r.ContentLength
	}
	res, err := s.store.PutSingle(r.Context(), sha, expectedSize, r.Body)
	if err != nil {
		s.writePutError(w, err)
		return
	}
	s.writePutResult(w, res)
}

func (s *Server) writePutResult(w http.ResponseWriter, res PutResult) {
	if !res.Complete {
		if res.CommittedOffset > 0 {
			w.Header().Set("Range", "bytes=0-"+strconv.FormatInt(res.CommittedOffset-1, 10))
		}
		w.WriteHeader(http.StatusPermanentRedirect) // 308 Resume Incomplete
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = fmt.Fprintf(w, "{\"id\":\"%s\",\"size\":%d}\n", res.ID, res.Size)
}

func (s *Server) writePutError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, ErrUploadBusy):
		w.Header().Set("Retry-After", "1")
		writeJSONErr(w, http.StatusServiceUnavailable, err.Error())
	case errors.Is(err, ErrQuotaExceeded):
		writeJSONErr(w, http.StatusInsufficientStorage, err.Error())
	case errors.Is(err, ErrHashMismatch), errors.Is(err, ErrSizeMismatch), errors.Is(err, ErrInvalidRange), errors.Is(err, ErrInvalidSHA):
		writeJSONErr(w, http.StatusBadRequest, err.Error())
	default:
		writeJSONErr(w, http.StatusInternalServerError, err.Error())
	}
}

func (s *Server) handlePublicGet(w http.ResponseWriter, r *http.Request) {
	sha, ok := CleanSHA256(r.PathValue("sha256"))
	if !ok {
		writeJSONErr(w, http.StatusBadRequest, "invalid sha256")
		return
	}
	if q := r.URL.Query(); q.Get("sig") != "" || s.apiToken == "" || r.Header.Get("Authorization") == "" {
		if _, err := VerifySignedRequest(r, s.secret, OpGet, sha, time.Now()); err != nil {
			writeJSONErr(w, http.StatusUnauthorized, "unauthorized")
			return
		}
	} else if !AuthorizeBearer(w, r, s.apiToken, s.authLimiter) {
		return
	}

	doneOp := s.store.beginOp()
	defer doneOp()
	s.serveBlobPooled(w, r, sha)
}

func (s *Server) handleInternalStats(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(s.store.Stats())
}

func (s *Server) handleInternalDelete(w http.ResponseWriter, r *http.Request) {
	sha, ok := CleanSHA256(r.PathValue("sha256"))
	if !ok {
		writeJSONErr(w, http.StatusBadRequest, "invalid sha256")
		return
	}
	size, deleted, err := s.store.DeleteBlob(sha)
	if err != nil {
		writeJSONErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	if !deleted {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = fmt.Fprintf(w, "{\"deleted\":true,\"freed_bytes\":%d}\n", size)
}

func setImmutableBlobHeaders(w http.ResponseWriter, sha string) {
	w.Header().Set("ETag", `"`+sha+`"`)
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	w.Header().Set("Content-Type", "application/octet-stream")
}

// serveBlobPooled serves blobs over HTTP/3 & HTTP/2 using:
// 1) 0-syscall RWMutex RAM ThumbCache for hot thumbnails (<= 64 KB)
// 2) Lock-free openat(O_NOATIME) + FADV_SEQUENTIAL (streams >= 1 MB) + zero-alloc 256 KB pooled pread64 loop
func (s *Server) serveBlobPooled(w http.ResponseWriter, r *http.Request, sha string) {
	rangeHdr := r.Header.Get("Range")

	// Fast path: 0-syscall RAM hit for thumbnails.
	if cached, ok := s.store.GetCachedThumb(sha); ok {
		if matchesIfNoneMatch(r.Header.Get("If-None-Match"), sha) {
			setImmutableBlobHeaders(w, sha)
			w.WriteHeader(http.StatusNotModified)
			return
		}
		serveBytesWithRange(w, r, sha, cached, rangeHdr)
		return
	}

	f, size, release, err := s.store.OpenBlob(r.Context(), sha)
	if err != nil {
		if errors.Is(err, ErrBlobNotFound) {
			http.NotFound(w, r)
			return
		}
		writeJSONErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	defer func() {
		_ = f.Close()
		release()
	}()

	if matchesIfNoneMatch(r.Header.Get("If-None-Match"), sha) {
		setImmutableBlobHeaders(w, sha)
		w.WriteHeader(http.StatusNotModified)
		return
	}

	// Cold thumbnail (<= 64 KB): skip disk read on HEAD; on GET read via pooled buffer and warm ThumbCache (1 copy).
	if size <= thumbCacheMaxEntryBytes && size > 0 && r.Method != http.MethodHead {
		bufPtr := s.store.bufPool.Get().(*[]byte)
		defer s.store.bufPool.Put(bufPtr)
		buf := (*bufPtr)[:size]
		n, rErr := readExactAt(f, buf, 0)
		if rErr != nil || int64(n) != size {
			writeJSONErr(w, http.StatusInternalServerError, "short read")
			return
		}
		s.store.CacheThumb(sha, buf)
		serveBytesWithRange(w, r, sha, buf, rangeHdr)
		return
	}

	start, _, length, ok := writeRangeResponseHeaders(w, sha, rangeHdr, size)
	if !ok || r.Method == http.MethodHead || length == 0 {
		return
	}

	if length >= minSequentialReadaheadBytes {
		fadviseSequential(f, start, length)
	}

	bufPtr := s.store.bufPool.Get().(*[]byte)
	defer s.store.bufPool.Put(bufPtr)
	buf := *bufPtr

	// Direct pread64 -> w.Write loop (0 heap allocs; uses full 256 KB buffer on HTTP/1.1, HTTP/2, and HTTP/3).
	off := start
	rem := length
	for rem > 0 {
		toRead := len(buf)
		if int64(toRead) > rem {
			toRead = int(rem)
		}
		n, rErr := f.ReadAt(buf[:toRead], off)
		if n > 0 {
			if _, wErr := w.Write(buf[:n]); wErr != nil {
				return // client disconnected
			}
			off += int64(n)
			rem -= int64(n)
		}
		if rErr != nil {
			if errors.Is(rErr, io.EOF) && rem == 0 {
				return
			}
			if r.Context().Err() == nil {
				log.Printf("[meatblob] pread %s at %d failed: %v", sha[:12], off, rErr)
				panic(http.ErrAbortHandler)
			}
			return
		}
	}
}

func readExactAt(f *os.File, dst []byte, off int64) (int, error) {
	total := 0
	for total < len(dst) {
		n, err := f.ReadAt(dst[total:], off+int64(total))
		total += n
		if err != nil {
			if errors.Is(err, io.EOF) && total == len(dst) {
				return total, nil
			}
			return total, err
		}
	}
	return total, nil
}

func writeRangeResponseHeaders(w http.ResponseWriter, sha, rangeHdr string, size int64) (start, end, length int64, ok bool) {
	var kind rangeKind
	start, end, kind = parseSingleByteRange(rangeHdr, size)
	if kind == rangeUnsatisfiable {
		w.Header().Set("Content-Range", "bytes */"+strconv.FormatInt(size, 10))
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return 0, 0, 0, false
	}
	setImmutableBlobHeaders(w, sha)
	if size > 0 {
		length = end - start + 1
	}
	if kind == rangePartial {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, size))
		w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
		w.WriteHeader(http.StatusOK)
	}
	return start, end, length, true
}

func serveBytesWithRange(w http.ResponseWriter, r *http.Request, sha string, data []byte, rangeHdr string) {
	start, end, length, ok := writeRangeResponseHeaders(w, sha, rangeHdr, int64(len(data)))
	if !ok || r.Method == http.MethodHead || length == 0 {
		return
	}
	_, _ = w.Write(data[start : end+1])
}

// matchesIfNoneMatch implements RFC 9110 §13.1.2 (weak tags W/"...", comma-separated lists, and *).
func matchesIfNoneMatch(hdr, sha string) bool {
	if hdr == "" {
		return false
	}
	target := `"` + sha + `"`
	for _, part := range strings.Split(hdr, ",") {
		tok := strings.TrimSpace(part)
		if tok == "*" {
			return true
		}
		tok = strings.TrimPrefix(tok, "W/")
		if tok == target {
			return true
		}
	}
	return false
}

// parseSingleByteRange implements RFC 9110 §14.1.2/§14.2:
// - Missing, non-`bytes=`, malformed, or multi-range headers -> rangeNone (serve 200 OK).
// - Valid satisfiable single `bytes=` range -> rangePartial (serve 206).
// - Valid unsatisfiable `bytes=` range -> rangeUnsatisfiable (serve 416).
func parseSingleByteRange(hdr string, size int64) (start, end int64, kind rangeKind) {
	if hdr == "" {
		if size == 0 {
			return 0, -1, rangeNone
		}
		return 0, size - 1, rangeNone
	}
	spec, hasPrefix := strings.CutPrefix(strings.TrimSpace(hdr), "bytes=")
	if !hasPrefix || strings.Contains(spec, ",") {
		if size == 0 {
			return 0, -1, rangeNone
		}
		return 0, size - 1, rangeNone
	}
	startStr, endStr, hasDash := strings.Cut(spec, "-")
	if !hasDash {
		if size == 0 {
			return 0, -1, rangeNone
		}
		return 0, size - 1, rangeNone
	}
	startStr = strings.TrimSpace(startStr)
	endStr = strings.TrimSpace(endStr)

	if startStr == "" {
		suffix, err := strconv.ParseInt(endStr, 10, 64)
		if err != nil || suffix < 0 {
			return 0, max(int64(-1), size-1), rangeNone
		}
		if suffix == 0 || size <= 0 {
			return 0, 0, rangeUnsatisfiable
		}
		if suffix >= size {
			return 0, size - 1, rangePartial
		}
		return size - suffix, size - 1, rangePartial
	}

	s, err := strconv.ParseInt(startStr, 10, 64)
	if err != nil || s < 0 {
		return 0, max(int64(-1), size-1), rangeNone
	}
	if endStr == "" {
		if size <= 0 || s >= size {
			return 0, 0, rangeUnsatisfiable
		}
		return s, size - 1, rangePartial
	}
	e, err := strconv.ParseInt(endStr, 10, 64)
	if err != nil || e < s {
		return 0, max(int64(-1), size-1), rangeNone
	}
	if size <= 0 || s >= size {
		return 0, 0, rangeUnsatisfiable
	}
	if e >= size {
		e = size - 1
	}
	return s, e, rangePartial
}

func writeJSONErr(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(struct {
		Error string `json:"error"`
	}{Error: msg})
}

// CertReloader hot-reloads TLS certificates atomically when tailscale cert renews them (zero lock on hot handshakes).
type CertReloader struct {
	certFile string
	keyFile  string

	active      atomic.Pointer[tls.Certificate]
	lastCheckNS atomic.Int64 // monotonic ns since startedAt
	startedAt   time.Time

	refreshMu sync.Mutex
	certMtime time.Time
	keyMtime  time.Time
}

func NewCertReloader(certFile, keyFile string) (*CertReloader, error) {
	cr := &CertReloader{
		certFile:  certFile,
		keyFile:   keyFile,
		startedAt: time.Now(),
	}
	if err := cr.reloadLocked(); err != nil {
		return nil, err
	}
	return cr, nil
}

func (cr *CertReloader) reloadLocked() error {
	cInfo, err := os.Stat(cr.certFile)
	if err != nil {
		return err
	}
	kInfo, err := os.Stat(cr.keyFile)
	if err != nil {
		return err
	}
	c, err := tls.LoadX509KeyPair(cr.certFile, cr.keyFile)
	if err != nil {
		return err
	}
	cr.active.Store(&c)
	cr.certMtime = cInfo.ModTime()
	cr.keyMtime = kInfo.ModTime()
	cr.lastCheckNS.Store(time.Since(cr.startedAt).Nanoseconds())
	return nil
}

func (cr *CertReloader) GetCertificate(_ *tls.ClientHelloInfo) (*tls.Certificate, error) {
	nowNS := time.Since(cr.startedAt).Nanoseconds()
	if nowNS-cr.lastCheckNS.Load() < int64(time.Minute) {
		return cr.active.Load(), nil
	}

	cr.refreshMu.Lock()
	defer cr.refreshMu.Unlock()

	nowNS = time.Since(cr.startedAt).Nanoseconds()
	if nowNS-cr.lastCheckNS.Load() < int64(time.Minute) {
		return cr.active.Load(), nil
	}
	// Advance check timestamp even if stat/reload fails so errors back off for 1 minute instead of hammering disk.
	cr.lastCheckNS.Store(nowNS)

	cInfo, cErr := os.Stat(cr.certFile)
	kInfo, kErr := os.Stat(cr.keyFile)
	if cErr != nil || kErr != nil {
		log.Printf("[meatblob] TLS cert stat warning: cert=%v key=%v", cErr, kErr)
		return cr.active.Load(), nil
	}
	if !cInfo.ModTime().Equal(cr.certMtime) || !kInfo.ModTime().Equal(cr.keyMtime) {
		if err := cr.reloadLocked(); err != nil {
			log.Printf("[meatblob] TLS cert reload failed (keeping prior cert): %v", err)
		} else {
			log.Printf("[meatblob] reloaded renewed TLS certificate from %s", cr.certFile)
		}
	}
	return cr.active.Load(), nil
}
