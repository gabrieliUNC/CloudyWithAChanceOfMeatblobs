package mirror

import (
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"cloudy/backend/internal/meatballmap"
	"cloudy/backend/internal/meatblob"
	"cloudy/backend/internal/sellbourne/gdrive"
	meatblobstore "cloudy/backend/internal/sellbourne/meatblob"
)

const (
	pollInterval          = 30 * time.Second
	safetySweepInterval   = 15 * time.Minute
	activeYieldPause      = 2 * time.Second
	minIdleBeforeMirrorMS = 2500
	softEvictRatio        = 0.90     // start evicting Drive-mirrored cold blobs at 90% of effective cap
	evictTargetRatio      = 0.85     // evict down to 85%
	evictMinBlobBytes     = 64 << 10 // never evict thumbnails (<= 64 KB)
	dbBackupInterval      = 24 * time.Hour
	maxPerBlobBackoff     = 30 * time.Minute
)

type retryInfo struct {
	attempts int
	nextAt   time.Time
}

// Worker continuously mirrors newly uploaded meatblob blobs to Google Drive,
// runs daily online SQLite backups on a separate read-only WAL connection,
// and performs DB-first cold eviction of Drive-confirmed blobs only above 90% cap.
type Worker struct {
	db       *meatballmap.Map
	hot      *meatblobstore.Store
	cold     *gdrive.Store
	notifyCh chan struct{}

	needsMirror atomic.Bool
	dirtyDB     atomic.Bool
	lastSweep   time.Time
	lastBackup  time.Time
	backoff     map[string]retryInfo
}

func NewWorker(db *meatballmap.Map, hot *meatblobstore.Store, cold *gdrive.Store) *Worker {
	w := &Worker{
		db:       db,
		hot:      hot,
		cold:     cold,
		notifyCh: make(chan struct{}, 1),
		backoff:  make(map[string]retryInfo),
	}
	w.needsMirror.Store(true)
	w.dirtyDB.Store(true)
	return w
}

// Notify wakes the mirror loop after new items commit or delete.
func (w *Worker) Notify() {
	if w == nil {
		return
	}
	w.needsMirror.Store(true)
	w.dirtyDB.Store(true)
	select {
	case w.notifyCh <- struct{}{}:
	default:
	}
}

func (w *Worker) Run(ctx context.Context) {
	log.Println("[mirror] async Google Drive mirror + daily DB backup started")
	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()

	for {
		w.step(ctx)
		select {
		case <-ctx.Done():
			log.Println("[mirror] shutting down")
			return
		case <-w.notifyCh:
		case <-ticker.C:
		}
	}
}

func isHotBusy(st meatblob.Stats) bool {
	return st.ActiveOps > 0 || (st.IdleMS >= 0 && st.IdleMS < minIdleBeforeMirrorMS)
}

func (w *Worker) step(ctx context.Context) {
	// Always check daily DB backup independently of meatblobd health or mirror backoff.
	defer w.maybeBackupDB(ctx)

	// 1. Check cold eviction up front so sustained upload bursts can reclaim space before hitting 100% cap.
	w.maybeColdEvict(ctx)

	if !w.needsMirror.Load() && time.Since(w.lastSweep) < safetySweepInterval {
		return
	}

	var cursorTime, cursorSHA string
	var sawSkippedBackoff bool

	for {
		if ctx.Err() != nil {
			return
		}
		st, err := w.hot.Stats(ctx, false)
		if err != nil {
			return
		}
		if isHotBusy(st) {
			timer := time.NewTimer(activeYieldPause)
			select {
			case <-timer.C:
				continue
			case <-ctx.Done():
				timer.Stop()
				return
			}
		}

		batch, err := w.db.ListBlobsMissingProviderAfter(ctx, meatblobstore.ProviderName, w.cold.Provider(), cursorTime, cursorSHA, 32)
		if err != nil {
			log.Printf("[mirror] query unmirrored failed: %v", err)
			return
		}
		if len(batch) == 0 {
			w.lastSweep = time.Now()
			if !sawSkippedBackoff {
				w.needsMirror.Store(false)
			}
			break
		}

		now := time.Now()
		var mirrored int
		for _, b := range batch {
			cursorTime = b.CreatedAt
			cursorSHA = b.SHA256

			if ctx.Err() != nil {
				return
			}
			if ri, ok := w.backoff[b.SHA256]; ok && now.Before(ri.nextAt) {
				sawSkippedBackoff = true
				continue
			}
			// Preempt promptly if iOS started a foreground burst.
			if live, sErr := w.hot.Stats(ctx, false); sErr == nil && isHotBusy(live) {
				return
			}

			if err := w.mirrorOne(ctx, b); err != nil {
				if errors.Is(err, context.Canceled) {
					return
				}
				ri := w.backoff[b.SHA256]
				ri.attempts++
				delay := min(maxPerBlobBackoff, time.Duration(30<<min(ri.attempts-1, 6))*time.Second)
				ri.nextAt = time.Now().Add(delay)
				w.backoff[b.SHA256] = ri
				sawSkippedBackoff = true
				log.Printf("[mirror] blob %s (%d B) failed (attempt %d, retry in %s): %v",
					b.SHA256[:12], b.SizeBytes, ri.attempts, delay, err)
				continue // skip poison pill; keep draining healthy blobs behind it!
			}
			delete(w.backoff, b.SHA256)
			mirrored++
		}

		if mirrored > 0 {
			if rem, err := w.db.CountBlobsMissingProvider(ctx, meatblobstore.ProviderName, w.cold.Provider()); err == nil {
				log.Printf("[mirror] replicated %d blob(s) to Google Drive (%d remaining)", mirrored, rem)
			}
			// Re-check cold eviction between batches during sustained upload bursts.
			w.maybeColdEvict(ctx)
		}
	}
}

func (w *Worker) mirrorOne(ctx context.Context, b meatballmap.BlobLocation) error {
	rc, contentLen, err := w.hot.OpenInternalBlob(ctx, b.SHA256)
	if err != nil {
		if errors.Is(err, meatblob.ErrBlobNotFound) {
			// NEVER wipe the sole remaining location row if disk is unmounted/missing!
			return fmt.Errorf("missing on meatblobd disk (refusing to drop unmirrored DB row): %w", err)
		}
		return err
	}
	defer rc.Close()

	size := b.SizeBytes
	if contentLen >= 0 {
		size = contentLen
	}

	driveID, err := w.cold.UploadStream(ctx, b.SHA256, size, "application/octet-stream", rc)
	if err != nil {
		return err
	}

	// Commit DB location under detached 5s context so SIGTERM never discards a finished Drive upload.
	dbCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	return w.db.AddBlobLocation(dbCtx, meatballmap.BlobLocation{
		SHA256:    b.SHA256,
		Provider:  w.cold.Provider(),
		RemoteID:  driveID,
		SizeBytes: size,
	})
}

func (w *Worker) maybeColdEvict(ctx context.Context) {
	st, err := w.hot.Stats(ctx, false)
	if err != nil || isHotBusy(st) {
		return
	}
	capBytes := st.EffectiveCapBytes
	if capBytes <= 0 {
		capBytes = st.MaxBytes
	}
	if capBytes <= 0 {
		return
	}
	softLimit := int64(float64(capBytes) * softEvictRatio)
	if st.UsedBytes < softLimit {
		return
	}
	target := int64(float64(capBytes) * evictTargetRatio)
	needFree := st.UsedBytes - target

	var freed int64
	var count int
	for freed < needFree && ctx.Err() == nil {
		if live, sErr := w.hot.Stats(ctx, false); sErr == nil && isHotBusy(live) {
			break
		}
		candidates, err := w.db.ListColdEvictableBlobs(ctx, meatblobstore.ProviderName, w.cold.Provider(), evictMinBlobBytes, 64)
		if err != nil || len(candidates) == 0 {
			break
		}
		progressed := false
		for _, c := range candidates {
			if freed >= needFree || ctx.Err() != nil {
				break
			}
			// DB-FIRST atomic deletion: only remove meatblob row if gdrive row is confirmed present.
			// Worst case on crash is a harmless disk orphan, NEVER a dangling SQLite pointer returning 404!
			removedDB, err := w.db.DeleteBlobLocationIfMirrored(ctx, c.SHA256, meatblobstore.ProviderName, w.cold.Provider())
			if err != nil || !removedDB {
				continue
			}
			if err := w.hot.DeleteInternalBlob(ctx, c.SHA256); err != nil {
				log.Printf("[mirror] cold-evict disk delete %s failed (DB already routed to Drive): %v", c.SHA256[:12], err)
				continue
			}
			freed += c.SizeBytes
			count++
			progressed = true
		}
		if !progressed {
			break
		}
	}
	if count > 0 {
		w.hot.InvalidateStatsCache()
		log.Printf("[mirror] cold-evicted %d mirrored blob(s) (freed %.1f MB; fallback served from Drive)", count, float64(freed)/1e6)
	}
}

func (w *Worker) maybeBackupDB(ctx context.Context) {
	if !w.lastBackup.IsZero() && time.Since(w.lastBackup) < dbBackupInterval {
		return
	}
	if !w.dirtyDB.Swap(false) {
		return
	}

	restoreDirty := true
	defer func() {
		if restoreDirty {
			w.dirtyDB.Store(true)
		}
	}()

	// Private 0700 temp directory so VACUUM INTO never creates world-readable files in /tmp.
	tmpDir, err := os.MkdirTemp("", "meatballmap-bak-*")
	if err != nil {
		return
	}
	defer os.RemoveAll(tmpDir)

	snapPath := filepath.Join(tmpDir, "meatballmap.db")
	if err := w.db.BackupTo(ctx, snapPath); err != nil {
		log.Printf("[mirror] db snapshot failed: %v", err)
		return
	}

	gzPath := filepath.Join(tmpDir, "meatballmap.db.gz")
	tmpGZ, err := os.OpenFile(gzPath, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return
	}
	defer tmpGZ.Close()

	src, err := os.Open(snapPath)
	if err != nil {
		return
	}
	gw := gzip.NewWriter(tmpGZ)
	_, copyErr := io.Copy(gw, src)
	_ = src.Close()
	closeErr := gw.Close()
	syncErr := tmpGZ.Sync()
	info, statErr := tmpGZ.Stat()
	if copyErr != nil || closeErr != nil || syncErr != nil || statErr != nil {
		return
	}

	name := fmt.Sprintf("meatballmap-%s.db.gz", time.Now().UTC().Format("2006-01-02"))
	if err := w.cold.UploadBackupFile(ctx, name, tmpGZ, info.Size()); err != nil {
		log.Printf("[mirror] db backup upload failed: %v", err)
		return
	}
	restoreDirty = false
	w.lastBackup = time.Now()
	log.Printf("[mirror] uploaded daily metadata backup %s (%.1f KB)", name, float64(info.Size())/1024)
}

// HydrateCAS performs a resumable, keyset-paginated, SHA-256-verified backfill pulling existing Google Drive blobs
// directly into meatblobd over Oracle's datacenter pipe (skips blobs already on disk and never loops on failures).
func HydrateCAS(ctx context.Context, db *meatballmap.Map, hot *meatblobstore.Store, cold *gdrive.Store, workers int) error {
	if workers <= 0 {
		workers = 4
	}
	totalMissing, err := db.CountBlobsMissingProvider(ctx, cold.Provider(), meatblobstore.ProviderName)
	if err != nil {
		return err
	}
	if totalMissing == 0 {
		log.Println("[hydrate-cas] all Google Drive blobs are already present in meatblobd!")
		return nil
	}
	log.Printf("[hydrate-cas] hydrating %d blob(s) from Google Drive -> meatblobd (%d workers)...", totalMissing, workers)

	var (
		doneCount  atomic.Int64
		doneBytes  atomic.Int64
		failCount  atomic.Int64
		quotaFull  atomic.Bool
		startTime  = time.Now()
		cursorTime string
		cursorSHA  string
	)

	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		batch, err := db.ListBlobsMissingProviderAfter(ctx, cold.Provider(), meatblobstore.ProviderName, cursorTime, cursorSHA, 200)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		// Advance keyset cursor strictly past this batch so permanent Drive 404s can NEVER infinite-loop!
		last := batch[len(batch)-1]
		cursorTime = last.CreatedAt
		cursorSHA = last.SHA256

		jobs := make(chan meatballmap.BlobLocation, len(batch))
		for _, b := range batch {
			jobs <- b
		}
		close(jobs)

		var wg sync.WaitGroup
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for b := range jobs {
					if ctx.Err() != nil || quotaFull.Load() {
						return
					}
					// Fast local HEAD check: skip WAN download if blob already landed on meatblobd disk!
					var written int64
					if exists, diskSize, hErr := hot.HeadInternalBlob(ctx, b.SHA256); hErr == nil && exists {
						written = diskSize
					} else {
						rc, contentLen, err := cold.DownloadStream(ctx, b.RemoteID)
						if err != nil {
							failCount.Add(1)
							log.Printf("[hydrate-cas] download %s failed: %v", b.SHA256[:12], err)
							continue
						}
						size := b.SizeBytes
						if contentLen >= 0 {
							size = contentLen
						}
						written, err = hot.IngestInternalBlob(ctx, b.SHA256, size, rc)
						_ = rc.Close()
						if err != nil {
							if errors.Is(err, meatblob.ErrQuotaExceeded) {
								quotaFull.Store(true)
								log.Printf("[hydrate-cas] stopped: meatblobd hard cap reached")
								return
							}
							failCount.Add(1)
							log.Printf("[hydrate-cas] ingest %s failed: %v", b.SHA256[:12], err)
							continue
						}
					}

					dbCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
					dbErr := db.AddBlobLocation(dbCtx, meatballmap.BlobLocation{
						SHA256:    b.SHA256,
						Provider:  meatblobstore.ProviderName,
						RemoteID:  b.SHA256,
						SizeBytes: written,
					})
					cancel()
					if dbErr != nil {
						failCount.Add(1)
						log.Printf("[hydrate-cas] db record %s failed: %v", b.SHA256[:12], dbErr)
						continue
					}
					n := doneCount.Add(1)
					totB := doneBytes.Add(written)
					if n%50 == 0 || n == totalMissing {
						sec := max(0.01, time.Since(startTime).Seconds())
						mb := float64(totB) / 1e6
						log.Printf("[hydrate-cas] %d / %d blobs (%.1f MB, %.1f MB/s)", n, totalMissing, mb, mb/sec)
					}
				}
			}()
		}
		wg.Wait()

		if quotaFull.Load() {
			break
		}
	}

	sec := max(0.01, time.Since(startTime).Seconds())
	mb := float64(doneBytes.Load()) / 1e6
	log.Printf("[hydrate-cas] complete: %d hydrated (%.1f MB in %.1fs, %.1f MB/s), %d failed",
		doneCount.Load(), mb, sec, mb/sec, failCount.Load())
	return nil
}
