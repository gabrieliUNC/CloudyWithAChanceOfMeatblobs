package meatblob

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	DefaultHardCapBytes   int64 = 140_000_000_000 // 140 GB hard cap on 150 GB XFS Always Free volume
	DefaultOSReserveBytes int64 = 5_000_000_000   // 5 GB filesystem safety reserve
	DefaultRAMCacheBytes  int64 = 256 << 20       // 256 MB RWMutex in-RAM hot thumbnail cache

	largeVideoDontNeedThreshold int64 = 32 << 20 // protect page cache for videos > 32 MB
	asyncWritebackWindow        int64 = 8 << 20  // initiate background writeback every 8 MB
	staleStagingTTL                   = 24 * time.Hour
	statFSCacheTTL                    = 2 * time.Second
)

var (
	ErrQuotaExceeded = errors.New("meatblob quota exceeded")
	ErrHashMismatch  = errors.New("sha256 content mismatch")
	ErrSizeMismatch  = errors.New("upload size mismatch")
	ErrInvalidRange  = errors.New("invalid content-range header")
	ErrBlobNotFound  = errors.New("blob not found")
	ErrUploadBusy    = errors.New("concurrent upload in progress for blob; retry")
	ErrStoreClosed   = errors.New("store closed")
)

type Config struct {
	RootDir        string
	HardCapBytes   int64
	OSReserveBytes int64
	RAMCacheBytes  int64
	WriteWorkers   int
}

type Stats struct {
	UsedBytes         int64 `json:"used_bytes"`
	ReservedBytes     int64 `json:"reserved_bytes"`
	MaxBytes          int64 `json:"max_bytes"`
	EffectiveCapBytes int64 `json:"effective_cap_bytes"`
	FSAvailBytes      int64 `json:"fs_avail_bytes"`
	FSTotalBytes      int64 `json:"fs_total_bytes"`
	ActiveOps         int64 `json:"active_ops"`
	IdleMS            int64 `json:"idle_ms"` // -1 when no public ops have run since boot
	ThumbCacheBytes   int64 `json:"thumb_cache_bytes"`
	ThumbCacheItems   int64 `json:"thumb_cache_items"`
}

type PutResult struct {
	ID              string
	Size            int64
	Complete        bool
	CommittedOffset int64
	AlreadyExisted  bool
}

type stagingState struct {
	inFlight     bool      // guarded by stagingMu (held ~50 ns on entry/exit, NEVER across I/O)
	committed    int64     // exact bytes durably written to staging/<sha>.part
	total        int64
	reserved     int64     // quota reservation held against hardCapBytes
	allocated    bool      // true once fallocate() reserved real XFS extents (not double-counted vs statfs)
	hasher       hash.Hash // in-RAM incremental SHA-256 (no .sha sidecar; crash-safe rehash on restart)
	prevEvictOff int64     // page-cache eviction watermark for large video uploads
	updatedAt    time.Time
}

type fsSnap struct {
	avail int64
	total int64
	valid bool
	at    time.Time
}

// Store is a high-throughput CAS blob engine tuned for Linux XFS/ext4:
// - 100% lock-free reads on immutable blobs (openat O_NOATIME + pread64 + RWMutex RAM ThumbCache)
// - 0-mutex single-shot uploads (O_EXCL temp + fdatasync + renameat2(RENAME_NOREPLACE) + XFS CIL dir fsync)
// - 50ns stagingMu map for resumable chunked videos (never held across I/O; instant 503 on same-SHA contention)
type Store struct {
	rootDir        string
	blobsDir       string
	stagingDir     string
	hardCapBytes   int64
	osReserveBytes int64
	startedAt      time.Time

	shards      [256]dirHandle
	stagingDirH dirHandle

	// closeMu RLock held by active store ops; Close() takes Lock() so dir FDs never close under in-flight ops.
	closeMu sync.RWMutex
	closed  atomic.Bool

	// quotaMu held ~10 ns for exact overflow-safe accounting without double-counting fallocate'd space.
	quotaMu         sync.Mutex
	usedBytes       int64
	reservedBytes   int64
	unallocReserved int64

	activeOps    atomic.Int64
	lastActiveNS atomic.Int64 // monotonic ns since startedAt (0 = no ops yet)
	tmpSeq       atomic.Uint64

	// Tiny ~50 ns lock around staging map & inFlight flags (NEVER held across network or disk I/O).
	stagingMu sync.Mutex
	staging   map[string]*stagingState

	// Serializes rare cold-eviction deletes so usedBytes never double-subtracts on any VFS.
	deleteMu sync.Mutex

	writeSem chan struct{}
	bufPool  sync.Pool // unified 256 KB buffer pool

	thumbCache *ThumbCache
	fsCached   atomic.Pointer[fsSnap]

	bgCancel context.CancelFunc
	bgWG     sync.WaitGroup
}

func OpenStore(cfg Config) (*Store, error) {
	if cfg.RootDir == "" {
		return nil, errors.New("meatblob RootDir required")
	}
	if cfg.HardCapBytes <= 0 {
		cfg.HardCapBytes = DefaultHardCapBytes
	}
	if cfg.OSReserveBytes < 0 {
		cfg.OSReserveBytes = 0
	}
	if cfg.WriteWorkers <= 0 {
		cfg.WriteWorkers = max(32, runtime.GOMAXPROCS(0)*16)
	}

	blobsDir := filepath.Join(cfg.RootDir, "blobs")
	stagingDir := filepath.Join(cfg.RootDir, "staging")
	if err := os.MkdirAll(blobsDir, 0o700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(stagingDir, 0o700); err != nil {
		return nil, err
	}

	s := &Store{
		rootDir:        cfg.RootDir,
		blobsDir:       blobsDir,
		stagingDir:     stagingDir,
		hardCapBytes:   cfg.HardCapBytes,
		osReserveBytes: cfg.OSReserveBytes,
		startedAt:      time.Now(),
		staging:        make(map[string]*stagingState),
		writeSem:       make(chan struct{}, cfg.WriteWorkers),
		thumbCache:     NewThumbCache(cfg.RAMCacheBytes),
	}
	s.bufPool.New = func() any { b := make([]byte, 256<<10); return &b }

	var err error
	s.stagingDirH, err = openDirHandle(stagingDir)
	if err != nil {
		return nil, err
	}

	// Pre-create all 256 shard directories once so hot-path reads/writes perform 0 mkdirat syscalls.
	for i := 0; i < 256; i++ {
		shardPath := filepath.Join(blobsDir, fmt.Sprintf("%02x", i))
		if err := os.MkdirAll(shardPath, 0o700); err != nil {
			s.closeHandles(i)
			return nil, err
		}
		h, err := openDirHandle(shardPath)
		if err != nil {
			s.closeHandles(i)
			return nil, err
		}
		s.shards[i] = h
	}

	if err := s.scanInitialUsage(); err != nil {
		s.closeHandles(256)
		return nil, err
	}
	s.refreshStatFS()

	bgCtx, cancel := context.WithCancel(context.Background())
	s.bgCancel = cancel
	s.bgWG.Add(1)
	go s.stagingReaperLoop(bgCtx)

	return s, nil
}

func (s *Store) closeHandles(shardCount int) {
	for i := 0; i < shardCount; i++ {
		s.shards[i].close()
	}
	s.stagingDirH.close()
}

func (s *Store) Close() error {
	if !s.closed.CompareAndSwap(false, true) {
		return nil
	}
	if s.bgCancel != nil {
		s.bgCancel()
	}
	s.bgWG.Wait()
	// Wait for all active store ops to finish before closing raw directory FDs.
	s.closeMu.Lock()
	s.closeHandles(256)
	s.closeMu.Unlock()
	return nil
}

func (s *Store) enterOp() bool {
	s.closeMu.RLock()
	if s.closed.Load() {
		s.closeMu.RUnlock()
		return false
	}
	return true
}

func (s *Store) exitOp() { s.closeMu.RUnlock() }

func (s *Store) scanInitialUsage() error {
	var total atomic.Int64
	var firstErr error
	var errOnce sync.Once

	workers := min(8, max(2, runtime.GOMAXPROCS(0)*2))
	jobs := make(chan int, 256)
	for i := 0; i < 256; i++ {
		jobs <- i
	}
	close(jobs)

	var wg sync.WaitGroup
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for idx := range jobs {
				sum, err := s.shards[idx].scanSizes()
				if err != nil {
					errOnce.Do(func() { firstErr = err })
					continue
				}
				total.Add(sum)
			}
		}()
	}
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	s.quotaMu.Lock()
	s.usedBytes = total.Load()
	s.quotaMu.Unlock()
	return nil
}

func shardByte(sha256Hex string) uint8 {
	return (hexVal(sha256Hex[0]) << 4) | hexVal(sha256Hex[1])
}

func hexVal(c byte) uint8 {
	switch {
	case c >= '0' && c <= '9':
		return c - '0'
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10
	default:
		return 0
	}
}

func (s *Store) stagingReaperLoop(ctx context.Context) {
	defer s.bgWG.Done()
	t := time.NewTicker(15 * time.Minute)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			s.reapStaleStaging(staleStagingTTL)
		case <-ctx.Done():
			return
		}
	}
}

func (s *Store) reapStaleStaging(maxAge time.Duration) {
	if !s.enterOp() {
		return
	}
	defer s.exitOp()

	cutoff := time.Now().Add(-maxAge)

	// 1. Collect expired non-in-flight entries under stagingMu, then unlink outside the lock.
	type victim struct {
		sha       string
		reserved  int64
		allocated bool
	}
	var victims []victim
	s.stagingMu.Lock()
	for sha, st := range s.staging {
		if !st.inFlight && st.updatedAt.Before(cutoff) {
			victims = append(victims, victim{sha: sha, reserved: st.reserved, allocated: st.allocated})
			delete(s.staging, sha)
		}
	}
	s.stagingMu.Unlock()

	for _, v := range victims {
		_, _ = s.stagingDirH.unlink(v.sha + ".part")
		s.releaseReserve(v.reserved, v.allocated)
	}

	// 2. Sweep disk-only orphans (e.g. from a prior crash), NEVER touching any SHA present in s.staging!
	entries, err := os.ReadDir(s.stagingDir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		info, err := e.Info()
		if err != nil || !info.ModTime().Before(cutoff) {
			continue
		}
		name := e.Name()
		if sha, isPart := strings.CutSuffix(name, ".part"); isPart && len(sha) == 64 {
			s.stagingMu.Lock()
			_, live := s.staging[sha]
			if !live {
				// Re-check under stagingMu so a concurrent PutChunk cannot adopt this file mid-unlink.
				_, _ = s.stagingDirH.unlink(name)
			}
			s.stagingMu.Unlock()
			continue
		}
		// Clean old .tmp / legacy .sha files.
		_, _ = s.stagingDirH.unlink(name)
	}
}

func (s *Store) refreshStatFS() fsSnap {
	avail, total, err := fstatFS(s.stagingDirH)
	if err == nil {
		snap := fsSnap{avail: avail, total: total, valid: true, at: time.Now()}
		s.fsCached.Store(&snap)
		return snap
	}
	if prev := s.fsCached.Load(); prev != nil {
		return *prev
	}
	return fsSnap{}
}

func (s *Store) getStatFS() fsSnap {
	if snap := s.fsCached.Load(); snap != nil && time.Since(snap.at) < statFSCacheTTL {
		return *snap
	}
	return s.refreshStatFS()
}

// effectiveCapLocked returns the real usable ceiling respecting both hardCapBytes and XFS free space.
// Because fallocate'd files are already reflected in snap.avail, only unallocReserved is deducted from snap.avail.
func (s *Store) effectiveCapLocked(snap fsSnap) int64 {
	capBytes := s.hardCapBytes
	if s.osReserveBytes > 0 {
		if !snap.valid {
			// Fail closed if statfs has never succeeded and OS reserve is enabled.
			return 0
		}
		availAfterReserve := snap.avail - s.osReserveBytes
		if availAfterReserve < 0 {
			availAfterReserve = 0
		}
		// Total ceiling = already-used + already-fallocated + remaining free XFS headroom.
		fallocated := s.reservedBytes - s.unallocReserved
		fsCap := s.usedBytes + fallocated + availAfterReserve
		if fsCap < capBytes {
			capBytes = fsCap
		}
	}
	return max(int64(0), capBytes)
}

func (s *Store) tryReserve(bytes int64, alreadyAllocatedOnDisk bool) bool {
	if bytes < 0 {
		return false
	}
	if bytes == 0 {
		return true
	}
	snap := s.getStatFS()
	s.quotaMu.Lock()
	defer s.quotaMu.Unlock()

	// Overflow-safe check against hardCapBytes.
	hardHeadroom := s.hardCapBytes - s.usedBytes - s.reservedBytes
	if bytes > hardHeadroom {
		return false
	}
	// Overflow-safe check against OS reserve (only for bytes not yet backed by disk extents).
	if !alreadyAllocatedOnDisk && s.osReserveBytes > 0 {
		if !snap.valid {
			return false
		}
		fsHeadroom := snap.avail - s.osReserveBytes - s.unallocReserved
		if bytes > fsHeadroom {
			return false
		}
	}
	s.reservedBytes += bytes
	if !alreadyAllocatedOnDisk {
		s.unallocReserved += bytes
	}
	return true
}

func (s *Store) markReservedAllocated(bytes int64) {
	if bytes <= 0 {
		return
	}
	s.quotaMu.Lock()
	s.unallocReserved = max(int64(0), s.unallocReserved-bytes)
	s.quotaMu.Unlock()
}

func (s *Store) releaseReserve(bytes int64, allocated bool) {
	if bytes <= 0 {
		return
	}
	s.quotaMu.Lock()
	s.reservedBytes = max(int64(0), s.reservedBytes-bytes)
	if !allocated {
		s.unallocReserved = max(int64(0), s.unallocReserved-bytes)
	}
	s.quotaMu.Unlock()
}

// commitQuota atomically transitions reserved -> usedBytes (zero transient double-count).
func (s *Store) commitQuota(reserved int64, allocated bool, written int64, newlyStored bool) {
	s.quotaMu.Lock()
	if reserved > 0 {
		s.reservedBytes = max(int64(0), s.reservedBytes-reserved)
		if !allocated {
			s.unallocReserved = max(int64(0), s.unallocReserved-reserved)
		}
	}
	if newlyStored && written > 0 {
		s.usedBytes += written
	}
	s.quotaMu.Unlock()
}

func (s *Store) beginOp() func() {
	s.activeOps.Add(1)
	s.lastActiveNS.Store(max(int64(1), time.Since(s.startedAt).Nanoseconds()))
	return func() {
		s.activeOps.Add(-1)
		s.lastActiveNS.Store(max(int64(1), time.Since(s.startedAt).Nanoseconds()))
	}
}

func (s *Store) acquireWrite(ctx context.Context) error {
	select {
	case s.writeSem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *Store) releaseWrite() { <-s.writeSem }

func (s *Store) Stats() Stats {
	snap := s.getStatFS()
	s.quotaMu.Lock()
	used := s.usedBytes
	res := s.reservedBytes
	effCap := s.effectiveCapLocked(snap)
	s.quotaMu.Unlock()

	tb, ti := s.thumbCache.Stats()
	lastNS := s.lastActiveNS.Load()
	idleMS := int64(-1)
	if lastNS > 0 {
		nowNS := time.Since(s.startedAt).Nanoseconds()
		idleMS = max(int64(0), (nowNS-lastNS)/int64(time.Millisecond))
	}
	return Stats{
		UsedBytes:         used,
		ReservedBytes:     res,
		MaxBytes:          s.hardCapBytes,
		EffectiveCapBytes: effCap,
		FSAvailBytes:      snap.avail,
		FSTotalBytes:      snap.total,
		ActiveOps:         s.activeOps.Load(),
		IdleMS:            idleMS,
		ThumbCacheBytes:   tb,
		ThumbCacheItems:   ti,
	}
}

func (s *Store) StatBlob(sha256Hex string) (int64, bool, error) {
	if !s.enterOp() {
		return 0, false, ErrStoreClosed
	}
	defer s.exitOp()
	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return 0, false, ErrInvalidSHA
	}
	return s.shards[shardByte(sha)].statFile(sha)
}

func (s *Store) GetCachedThumb(sha256Hex string) ([]byte, bool) {
	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return nil, false
	}
	return s.thumbCache.Get(sha)
}

func (s *Store) CacheThumb(sha256Hex string, data []byte) {
	if sha, ok := CleanSHA256(sha256Hex); ok {
		s.thumbCache.Put(sha, data)
	}
}

// OpenBlob opens an immutable blob with O_NOATIME (100% lock-free). Caller must call release() when done.
func (s *Store) OpenBlob(_ context.Context, sha256Hex string) (*os.File, int64, func(), error) {
	if !s.enterOp() {
		return nil, 0, nil, ErrStoreClosed
	}
	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		s.exitOp()
		return nil, 0, nil, ErrInvalidSHA
	}
	f, size, err := s.shards[shardByte(sha)].openReadNoAtime(sha)
	if err != nil {
		s.exitOp()
		if errors.Is(err, os.ErrNotExist) {
			return nil, 0, nil, ErrBlobNotFound
		}
		return nil, 0, nil, err
	}
	return f, size, s.exitOp, nil
}

// DeleteBlob removes an immutable blob from disk; deleteMu + unlink's removed bool prevents double-subtraction.
func (s *Store) DeleteBlob(sha256Hex string) (int64, bool, error) {
	if !s.enterOp() {
		return 0, false, ErrStoreClosed
	}
	defer s.exitOp()
	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return 0, false, ErrInvalidSHA
	}
	s.deleteMu.Lock()
	defer s.deleteMu.Unlock()

	idx := shardByte(sha)
	size, exists, err := s.shards[idx].statFile(sha)
	if err != nil || !exists {
		return 0, false, err
	}
	removed, err := s.shards[idx].unlink(sha)
	if err != nil || !removed {
		return 0, false, err
	}
	_ = s.shards[idx].sync()
	s.thumbCache.Delete(sha)
	s.quotaMu.Lock()
	s.usedBytes = max(int64(0), s.usedBytes-size)
	s.quotaMu.Unlock()
	return size, true, nil
}

func (s *Store) uniqueTmpName(sha string) string {
	return sha + "." + strconv.FormatUint(s.tmpSeq.Add(1), 36) + ".tmp"
}

// dropIdleStaging cleans up any idle staging entry & .part file for sha after sha is already published.
func (s *Store) dropIdleStaging(sha string) {
	s.stagingMu.Lock()
	st, ok := s.staging[sha]
	if !ok || st.inFlight {
		s.stagingMu.Unlock()
		return
	}
	delete(s.staging, sha)
	s.stagingMu.Unlock()

	_, _ = s.stagingDirH.unlink(sha + ".part")
	s.releaseReserve(st.reserved, st.allocated)
}

// PutSingle ingests a complete blob in 1 pass with SHA-256 verification, fdatasync, renameat2, and XFS CIL dir fsync.
// Pass expectedSize < 0 if size is unknown upfront; expectedSize >= 0 enforces exact byte count (including 0-byte).
func (s *Store) PutSingle(ctx context.Context, sha256Hex string, expectedSize int64, body io.Reader) (PutResult, error) {
	if !s.enterOp() {
		return PutResult{}, ErrStoreClosed
	}
	defer s.exitOp()

	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return PutResult{}, ErrInvalidSHA
	}
	idx := shardByte(sha)

	if size, exists, err := s.shards[idx].statFile(sha); err != nil {
		return PutResult{}, err
	} else if exists {
		s.dropIdleStaging(sha)
		return PutResult{ID: sha, Size: size, Complete: true, AlreadyExisted: true}, nil
	}

	if err := s.acquireWrite(ctx); err != nil {
		return PutResult{}, err
	}
	defer s.releaseWrite()

	if size, exists, err := s.shards[idx].statFile(sha); err != nil {
		return PutResult{}, err
	} else if exists {
		s.dropIdleStaging(sha)
		return PutResult{ID: sha, Size: size, Complete: true, AlreadyExisted: true}, nil
	}

	var reserved int64
	var allocated bool
	if expectedSize > 0 {
		if !s.tryReserve(expectedSize, false) {
			return PutResult{}, ErrQuotaExceeded
		}
		reserved = expectedSize
	}
	released := false
	defer func() {
		if !released {
			s.releaseReserve(reserved, allocated)
		}
	}()

	tmpName := s.uniqueTmpName(sha)
	f, err := s.stagingDirH.openStagingExcl(tmpName)
	if err != nil {
		return PutResult{}, err
	}
	cleanup := true
	defer func() {
		if f != nil {
			_ = f.Close()
		}
		if cleanup {
			_, _ = s.stagingDirH.unlink(tmpName)
		}
	}()

	if expectedSize > 0 {
		alloc, err := preallocateKeepSize(f, expectedSize)
		if err != nil {
			return PutResult{}, err
		}
		if alloc {
			allocated = true
			s.markReservedAllocated(expectedSize)
		}
	}

	bufPtr := s.bufPool.Get().(*[]byte)
	defer s.bufPool.Put(bufPtr)
	buf := *bufPtr

	hasher := sha256.New()
	var written int64
	var lastSyncOff int64
	var smallMem []byte
	if expectedSize > 0 && expectedSize <= thumbCacheMaxEntryBytes {
		smallMem = make([]byte, 0, expectedSize)
	}

	for {
		if err := ctx.Err(); err != nil {
			return PutResult{}, err
		}
		n, rErr := body.Read(buf)
		if n > 0 {
			chunk := buf[:n]
			if expectedSize < 0 {
				if !s.tryReserve(int64(n), false) {
					return PutResult{}, ErrQuotaExceeded
				}
				reserved += int64(n)
			} else if written+int64(n) > expectedSize {
				return PutResult{}, ErrSizeMismatch
			}
			nw, wErr := f.WriteAt(chunk, written)
			if nw > 0 {
				_, _ = hasher.Write(chunk[:nw])
				written += int64(nw)
				if smallMem != nil && written <= thumbCacheMaxEntryBytes {
					smallMem = append(smallMem, chunk[:nw]...)
				}
			}
			if wErr != nil {
				if isNoSpaceErr(wErr) {
					return PutResult{}, ErrQuotaExceeded
				}
				return PutResult{}, wErr
			}
			if written-lastSyncOff >= asyncWritebackWindow {
				syncFileRangeAsync(f, lastSyncOff, written-lastSyncOff)
				lastSyncOff = written
			}
		}
		if rErr == io.EOF {
			break
		}
		if rErr != nil {
			return PutResult{}, rErr
		}
	}

	if expectedSize >= 0 && written != expectedSize {
		return PutResult{}, ErrSizeMismatch
	}
	if hex.EncodeToString(hasher.Sum(nil)) != sha {
		return PutResult{}, ErrHashMismatch
	}

	if err := fdatasyncFile(f); err != nil {
		return PutResult{}, err
	}
	if written > largeVideoDontNeedThreshold {
		fadviseDontNeed(f, 0, written)
	}
	if err := f.Close(); err != nil {
		f = nil
		return PutResult{}, err
	}
	f = nil

	existed, err := renameNoReplace(s.stagingDirH, tmpName, s.shards[idx], sha)
	if err != nil {
		return PutResult{}, err
	}
	cleanup = false
	s.commitQuota(reserved, allocated, written, !existed)
	released = true
	if existed {
		_, _ = s.stagingDirH.unlink(tmpName)
	} else {
		if err := s.shards[idx].sync(); err != nil {
			return PutResult{}, err
		}
	}
	s.dropIdleStaging(sha)

	if len(smallMem) > 0 && int64(len(smallMem)) == written {
		s.thumbCache.PutOwned(sha, smallMem)
	}
	return PutResult{ID: sha, Size: written, Complete: true, AlreadyExisted: existed}, nil
}

// ProbeResumable handles `Content-Range: bytes */<total>` probes cleanly against total.
func (s *Store) ProbeResumable(sha256Hex string, total int64) (PutResult, error) {
	if !s.enterOp() {
		return PutResult{}, ErrStoreClosed
	}
	defer s.exitOp()

	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return PutResult{}, ErrInvalidSHA
	}
	idx := shardByte(sha)
	if size, exists, err := s.shards[idx].statFile(sha); err != nil {
		return PutResult{}, err
	} else if exists {
		return PutResult{ID: sha, Size: size, Complete: true, AlreadyExisted: true}, nil
	}

	s.stagingMu.Lock()
	if st, exists := s.staging[sha]; exists {
		committed := st.committed
		stTotal := st.total
		s.stagingMu.Unlock()
		if total > 0 && stTotal != total {
			return PutResult{Complete: false, CommittedOffset: 0}, nil
		}
		return PutResult{Complete: false, CommittedOffset: committed}, nil
	}
	s.stagingMu.Unlock()

	if partSize, exists, err := s.stagingDirH.statFile(sha + ".part"); err == nil && exists && partSize > 0 {
		if total <= 0 || partSize <= total {
			return PutResult{Complete: false, CommittedOffset: partSize}, nil
		}
	}
	return PutResult{Complete: false, CommittedOffset: 0}, nil
}

// PutChunk handles `Content-Range: bytes <start>-<end>/<total>` resumable uploads:
// - Holds stagingMu for ~50 ns only (never across I/O); same-SHA overlap returns ErrUploadBusy (503 Retry-After: 1).
// - Keeps incremental hash.Hash in RAM (zero .sha sidecars; on rare server restart, rehashes actual on-disk bytes).
func (s *Store) PutChunk(ctx context.Context, sha256Hex string, start, end, total int64, body io.Reader) (PutResult, error) {
	if !s.enterOp() {
		return PutResult{}, ErrStoreClosed
	}
	defer s.exitOp()

	sha, ok := CleanSHA256(sha256Hex)
	if !ok {
		return PutResult{}, ErrInvalidSHA
	}
	if start < 0 || end < start || total <= 0 || end >= total {
		return PutResult{}, ErrInvalidRange
	}
	idx := shardByte(sha)

	if size, exists, err := s.shards[idx].statFile(sha); err != nil {
		return PutResult{}, err
	} else if exists {
		s.dropIdleStaging(sha)
		return PutResult{ID: sha, Size: size, Complete: true, AlreadyExisted: true}, nil
	}

	if err := s.acquireWrite(ctx); err != nil {
		return PutResult{}, err
	}
	defer s.releaseWrite()

	// Claim exclusive inFlight ownership for sha under ~50 ns stagingMu (never held across I/O).
	s.stagingMu.Lock()
	st, existedInMap := s.staging[sha]
	if existedInMap {
		if st.inFlight {
			s.stagingMu.Unlock()
			return PutResult{}, ErrUploadBusy
		}
		st.inFlight = true
	} else {
		st = &stagingState{inFlight: true, total: total, updatedAt: time.Now()}
		s.staging[sha] = st
	}
	s.stagingMu.Unlock()

	keepInMap := true
	defer func() {
		s.stagingMu.Lock()
		if keepInMap {
			st.inFlight = false
			st.updatedAt = time.Now()
		} else {
			delete(s.staging, sha)
		}
		s.stagingMu.Unlock()
	}()

	partName := sha + ".part"

	// Re-check canonical blob after claiming sha (e.g. concurrent PutSingle won).
	if size, exists, err := s.shards[idx].statFile(sha); err != nil {
		return PutResult{}, err
	} else if exists {
		if existedInMap {
			_, _ = s.stagingDirH.unlink(partName)
			s.releaseReserve(st.reserved, st.allocated)
		}
		keepInMap = false
		return PutResult{ID: sha, Size: size, Complete: true, AlreadyExisted: true}, nil
	}

	// First visit in this process: recover existing .part (rehashing disk bytes for power-loss safety) or initialize fresh.
	if !existedInMap {
		if err := s.initNewStaging(st, total, partName); err != nil {
			keepInMap = false
			return PutResult{}, err
		}
	}
	if st.total != total {
		return PutResult{}, ErrSizeMismatch
	}

	curCommitted := st.committed

	// Client jumped ahead of server offset -> tell client true committed offset via 308.
	if start > curCommitted {
		return PutResult{Complete: false, CommittedOffset: curCommitted}, nil
	}

	// Overlapping retry chunk: discard already-committed prefix bytes cleanly.
	skip := curCommitted - start
	chunkLen := end - start + 1
	if skip >= chunkLen {
		return PutResult{Complete: false, CommittedOffset: curCommitted}, nil
	}
	if skip > 0 {
		if _, err := io.CopyN(io.Discard, body, skip); err != nil {
			if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
				return PutResult{Complete: false, CommittedOffset: curCommitted}, nil
			}
			return PutResult{}, err
		}
	}
	need := chunkLen - skip

	var (
		f   *os.File
		err error
	)
	if curCommitted == 0 {
		// Truncate any stale/oversized .part cleanly before writing byte 0.
		f, err = s.stagingDirH.openStagingTrunc(partName)
		if err != nil {
			return PutResult{}, err
		}
		alloc, pErr := preallocateKeepSize(f, total)
		if pErr != nil {
			_ = f.Close()
			_, _ = s.stagingDirH.unlink(partName)
			s.releaseReserve(st.reserved, st.allocated)
			keepInMap = false
			return PutResult{}, pErr
		}
		if alloc {
			st.allocated = true
			s.markReservedAllocated(total)
		}
	} else {
		// Open WITHOUT O_CREAT and assert on-disk size >= curCommitted (prevents sparse zero-hole corruption).
		var diskSize int64
		f, diskSize, err = s.stagingDirH.openStagingExisting(partName)
		if err != nil || diskSize < curCommitted {
			if f != nil {
				_ = f.Close()
			}
			_, _ = s.stagingDirH.unlink(partName)
			s.releaseReserve(st.reserved, st.allocated)
			keepInMap = false
			return PutResult{Complete: false, CommittedOffset: 0}, nil
		}
	}
	defer func() {
		if f != nil {
			_ = f.Close()
		}
	}()

	bufPtr := s.bufPool.Get().(*[]byte)
	defer s.bufPool.Put(bufPtr)
	buf := *bufPtr

	writeStart := curCommitted
	writeOff := writeStart
	remaining := need

	for remaining > 0 {
		if err := ctx.Err(); err != nil {
			st.committed = writeOff
			return PutResult{}, err
		}
		toRead := len(buf)
		if int64(toRead) > remaining {
			toRead = int(remaining)
		}
		n, rErr := body.Read(buf[:toRead])
		if n > 0 {
			chunk := buf[:n]
			// Write to disk FIRST, then advance hasher strictly by bytes actually written!
			nw, wErr := f.WriteAt(chunk, writeOff)
			if nw > 0 {
				_, _ = st.hasher.Write(chunk[:nw])
				writeOff += int64(nw)
				remaining -= int64(nw)
			}
			if wErr != nil {
				st.committed = writeOff
				if isNoSpaceErr(wErr) {
					return PutResult{}, ErrQuotaExceeded
				}
				return PutResult{}, wErr
			}
		}
		if rErr == io.EOF {
			break
		}
		if rErr != nil {
			st.committed = writeOff
			return PutResult{}, rErr
		}
	}

	if writeOff < total {
		// Asynchronous writeback hint on large chunks + drop prior flushed chunk from page cache.
		if writeOff-writeStart >= asyncWritebackWindow/2 {
			syncFileRangeAsync(f, writeStart, writeOff-writeStart)
		}
		if total > largeVideoDontNeedThreshold && writeStart-st.prevEvictOff >= asyncWritebackWindow {
			syncFileRangeWaitAndDrop(f, st.prevEvictOff, writeStart-st.prevEvictOff)
			st.prevEvictOff = writeStart
		}
		st.committed = writeOff
		return PutResult{Complete: false, CommittedOffset: writeOff}, nil
	}

	// Final byte reached: verify full-file SHA-256 (0 disk re-read in normal flow).
	// Note: do NOT set st.committed = total until commit succeeds so retries never wedge on 308!
	if hex.EncodeToString(st.hasher.Sum(nil)) != sha {
		_ = f.Close()
		f = nil
		_, _ = s.stagingDirH.unlink(partName)
		s.releaseReserve(st.reserved, st.allocated)
		keepInMap = false
		return PutResult{}, ErrHashMismatch
	}

	if err := fdatasyncFile(f); err != nil {
		st.committed = writeOff
		// If final fdatasync fails (rare EIO), drop staging so client restarts cleanly instead of wedging.
		_ = f.Close()
		f = nil
		_, _ = s.stagingDirH.unlink(partName)
		s.releaseReserve(st.reserved, st.allocated)
		keepInMap = false
		return PutResult{}, err
	}
	if total > largeVideoDontNeedThreshold {
		fadviseDontNeed(f, st.prevEvictOff, total-st.prevEvictOff)
	}
	if err := f.Close(); err != nil {
		f = nil
		_, _ = s.stagingDirH.unlink(partName)
		s.releaseReserve(st.reserved, st.allocated)
		keepInMap = false
		return PutResult{}, err
	}
	f = nil

	existed, err := renameNoReplace(s.stagingDirH, partName, s.shards[idx], sha)
	if err != nil {
		_, _ = s.stagingDirH.unlink(partName)
		s.releaseReserve(st.reserved, st.allocated)
		keepInMap = false
		return PutResult{}, err
	}
	s.commitQuota(st.reserved, st.allocated, total, !existed)
	keepInMap = false
	if existed {
		_, _ = s.stagingDirH.unlink(partName)
	} else {
		if err := s.shards[idx].sync(); err != nil {
			return PutResult{}, err
		}
	}

	return PutResult{ID: sha, Size: total, Complete: true, AlreadyExisted: existed}, nil
}

// initNewStaging recovers any valid .part file left by a prior process crash (by rehashing actual on-disk bytes
// via pooled 256 KB reads so XFS power-loss zero-extents are always detected) or initializes fresh at offset 0.
func (s *Store) initNewStaging(st *stagingState, total int64, partName string) error {
	h := sha256.New()
	var committed int64
	var alreadyAllocated bool

	if f, diskSize, err := s.stagingDirH.openStagingExisting(partName); err == nil {
		if diskSize > 0 && diskSize < total {
			bufPtr := s.bufPool.Get().(*[]byte)
			copied, hErr := io.CopyBuffer(h, io.NewSectionReader(f, 0, diskSize), *bufPtr)
			s.bufPool.Put(bufPtr)
			if hErr == nil && copied == diskSize {
				committed = diskSize
				alreadyAllocated = true // extents already on disk from prior run
			} else {
				h.Reset()
			}
		}
		_ = f.Close()
	}

	if !s.tryReserve(total, alreadyAllocated) {
		return ErrQuotaExceeded
	}
	st.committed = committed
	st.total = total
	st.reserved = total
	st.allocated = alreadyAllocated
	st.hasher = h
	st.updatedAt = time.Now()
	return nil
}

// ParseContentRange parses Google Drive / RFC 7233 Content-Range headers:
// - `bytes */<total>` -> isProbe=true
// - `bytes <start>-<end>/<total>` -> isProbe=false
func ParseContentRange(raw string) (start, end, total int64, isProbe bool, err error) {
	raw = strings.TrimSpace(raw)
	rest, ok := strings.CutPrefix(raw, "bytes ")
	if !ok {
		return 0, 0, 0, false, ErrInvalidRange
	}
	rangePart, totalStr, ok := strings.Cut(rest, "/")
	if !ok {
		return 0, 0, 0, false, ErrInvalidRange
	}
	total, err = strconv.ParseInt(strings.TrimSpace(totalStr), 10, 64)
	if err != nil || total <= 0 {
		return 0, 0, 0, false, ErrInvalidRange
	}
	if strings.TrimSpace(rangePart) == "*" {
		return 0, 0, total, true, nil
	}
	startStr, endStr, ok := strings.Cut(rangePart, "-")
	if !ok {
		return 0, 0, 0, false, ErrInvalidRange
	}
	start, err = strconv.ParseInt(strings.TrimSpace(startStr), 10, 64)
	if err != nil || start < 0 {
		return 0, 0, 0, false, ErrInvalidRange
	}
	end, err = strconv.ParseInt(strings.TrimSpace(endStr), 10, 64)
	if err != nil || end < start || end >= total {
		return 0, 0, 0, false, ErrInvalidRange
	}
	return start, end, total, false, nil
}
