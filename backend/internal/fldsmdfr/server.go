package fldsmdfr

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"

	"cloudy/backend/internal/meatballmap"
	"cloudy/backend/internal/meatblob"
	"cloudy/backend/internal/sellbourne"
)

// Optional interface implemented by meatblobstore.Store for zero-goroutine batch HMAC minting,
// liveness failover, and post-eviction commit verification.
type hotFastStore interface {
	EffectiveHeadroom(ctx context.Context) (int64, error)
	SignMealPassDirect(sha256Hex string, sizeBytes int64) (sellbourne.MealPass, error)
	HeadInternalBlob(ctx context.Context, sha256Hex string) (bool, int64, error)
}

const (
	maxSingleBodyBytes = 64 << 10 // 64 KB
	maxBatchBodyBytes  = 2 << 20  // 2 MB
	gzipMinBytes       = 1024
)

var gzipPool = sync.Pool{
	New: func() any {
		gw, _ := gzip.NewWriterLevel(nil, gzip.BestSpeed)
		return gw
	},
}

type Server struct {
	store       sellbourne.BaitAndTackleStore
	fallback    sellbourne.BaitAndTackleStore
	db          *meatballmap.Map
	token       string
	onCommit    func()
	authLimiter *meatblob.AuthFailLimiter
	mux         *http.ServeMux
}

func NewTieredServer(
	primary sellbourne.BaitAndTackleStore,
	fallback sellbourne.BaitAndTackleStore,
	db *meatballmap.Map,
	apiToken string,
	onCommit func(),
) *Server {
	return NewTieredServerWithLimiter(primary, fallback, db, apiToken, onCommit, nil)
}

func NewTieredServerWithLimiter(
	primary sellbourne.BaitAndTackleStore,
	fallback sellbourne.BaitAndTackleStore,
	db *meatballmap.Map,
	apiToken string,
	onCommit func(),
	limiter *meatblob.AuthFailLimiter,
) *Server {
	if limiter == nil {
		limiter = meatblob.NewAuthFailLimiter()
	}
	s := &Server{
		store:       primary,
		fallback:    fallback,
		db:          db,
		token:       apiToken,
		onCommit:    onCommit,
		authLimiter: limiter,
		mux:         http.NewServeMux(),
	}
	s.mux.HandleFunc("GET /healthz", s.handleHealthz)
	s.mux.HandleFunc("GET /v1/health", s.requireAuth(s.handleHealth))
	s.mux.HandleFunc("POST /v1/mealpass", s.requireAuth(s.handleMealPass))
	s.mux.HandleFunc("POST /v1/mealpass/batch", s.requireAuth(s.handleMealPassBatch))
	s.mux.HandleFunc("GET /v1/orderup/{sha256}", s.requireAuth(s.handleOrderUp))
	s.mux.HandleFunc("POST /v1/orderup/batch", s.requireAuth(s.handleOrderUpBatch))
	s.mux.HandleFunc("POST /v1/items", s.requireAuth(s.handleCreateItem))
	s.mux.HandleFunc("POST /v1/items/batch", s.requireAuth(s.handleCreateItemsBatch))
	s.mux.HandleFunc("POST /v1/items/media-tiers", s.requireAuth(s.handleUpdateItemTiers))
	s.mux.HandleFunc("GET /v1/items", s.requireAuth(s.handleListItems))
	s.mux.HandleFunc("DELETE /v1/items/{id}", s.requireAuth(s.handleDeleteItem))
	s.mux.HandleFunc("POST /v1/items/delete", s.requireAuth(s.handleDeleteItemsBatch))
	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.mux.ServeHTTP(w, r)
}

func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !meatblob.AuthorizeBearer(w, r, s.token, s.authLimiter) {
			return
		}
		next(w, r)
	}
}

// handleHealthz is a zero-leak unauthenticated liveness probe for external monitors.
func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, r, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if err := s.db.Ping(r.Context()); err != nil {
		writeErr(w, r, http.StatusInternalServerError, "health db ping", err)
		return
	}
	status, err := s.store.WaterTest(r.Context())
	if err != nil && s.fallback != nil {
		log.Printf("primary health (%s) failed, falling back to %s: %v", s.store.Provider(), s.fallback.Provider(), err)
		status, err = s.fallback.WaterTest(r.Context())
	}
	if err != nil {
		writeErr(w, r, http.StatusBadGateway, "health water-test", err)
		return
	}
	writeJSON(w, r, http.StatusOK, status)
}

func (s *Server) handleMealPass(w http.ResponseWriter, r *http.Request) {
	var req mealPassReq
	if !decodeJSON(w, r, &req, maxSingleBodyBytes) {
		return
	}
	passes, status, err := s.issueMealPasses(r.Context(), []mealPassReq{req})
	if err != nil {
		writeErrOrMsg(w, r, status, "mealpass", err)
		return
	}
	sha, _ := meatblob.CleanSHA256(req.SHA256)
	writeJSON(w, r, http.StatusOK, passes[sha])
}

type mealPassReq struct {
	SHA256      string `json:"sha256"`
	SizeBytes   int64  `json:"size_bytes"`
	ContentType string `json:"content_type"`
}

func (s *Server) handleMealPassBatch(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Blobs []mealPassReq `json:"blobs"`
	}
	if !decodeJSON(w, r, &req, maxBatchBodyBytes) {
		return
	}
	if len(req.Blobs) == 0 || len(req.Blobs) > 100 {
		writeErrMsg(w, r, http.StatusBadRequest, "blobs must contain 1..100 entries")
		return
	}
	passes, status, err := s.issueMealPasses(r.Context(), req.Blobs)
	if err != nil {
		writeErrOrMsg(w, r, status, "mealpass batch", err)
		return
	}
	writeJSON(w, r, http.StatusOK, map[string]any{"passes": passes})
}

func (s *Server) issueMealPasses(ctx context.Context, blobs []mealPassReq) (map[string]sellbourne.MealPass, int, error) {
	unique := make([]mealPassReq, 0, len(blobs))
	shas := make([]string, 0, len(blobs))
	seen := make(map[string]struct{}, len(blobs))
	for _, b := range blobs {
		if b.SizeBytes < 0 {
			return nil, http.StatusBadRequest, errors.New("size_bytes must be >= 0")
		}
		sha, ok := meatblob.CleanSHA256(b.SHA256)
		if !ok {
			return nil, http.StatusBadRequest, errors.New("invalid sha256: " + b.SHA256)
		}
		if _, dup := seen[sha]; !dup {
			seen[sha] = struct{}{}
			b.SHA256 = sha
			unique = append(unique, b)
			shas = append(shas, sha)
		}
	}

	existingPrimary, err := s.db.GetBlobs(ctx, shas, s.store.Provider())
	if err != nil {
		return nil, http.StatusInternalServerError, err
	}

	passes := make(map[string]sellbourne.MealPass, len(unique))
	var afterPrimary []mealPassReq
	var afterPrimarySHAs []string
	for _, b := range unique {
		if remoteID, ok := existingPrimary[b.SHA256]; ok {
			passes[b.SHA256] = sellbourne.MealPass{
				Provider: s.store.Provider(),
				Existing: &sellbourne.TackleBox{Provider: s.store.Provider(), Id: remoteID},
			}
		} else {
			afterPrimary = append(afterPrimary, b)
			afterPrimarySHAs = append(afterPrimarySHAs, b.SHA256)
		}
	}

	// Dedup against cold fallback store too so already-archived/evicted blobs are never re-uploaded over WAN.
	var misses []mealPassReq
	if len(afterPrimary) > 0 && s.fallback != nil {
		existingCold, err := s.db.GetBlobs(ctx, afterPrimarySHAs, s.fallback.Provider())
		if err != nil {
			return nil, http.StatusInternalServerError, err
		}
		for _, b := range afterPrimary {
			if remoteID, ok := existingCold[b.SHA256]; ok {
				passes[b.SHA256] = sellbourne.MealPass{
					Provider: s.fallback.Provider(),
					Existing: &sellbourne.TackleBox{Provider: s.fallback.Provider(), Id: remoteID},
				}
			} else {
				misses = append(misses, b)
			}
		}
	} else {
		misses = afterPrimary
	}

	var remoteMisses []mealPassReq
	if len(misses) > 0 {
		if hot, ok := s.store.(hotFastStore); ok {
			headroom, hErr := hot.EffectiveHeadroom(ctx)
			if hErr == nil {
				for _, b := range misses {
					if b.SizeBytes <= headroom {
						if pass, sErr := hot.SignMealPassDirect(b.SHA256, b.SizeBytes); sErr == nil {
							passes[b.SHA256] = pass
							headroom -= b.SizeBytes
							continue
						}
					}
					remoteMisses = append(remoteMisses, b)
				}
			} else {
				remoteMisses = misses
			}
		} else {
			remoteMisses = misses
		}
	}

	if len(remoteMisses) > 0 {
		targetStore := s.store
		if _, isHot := s.store.(hotFastStore); isHot {
			if s.fallback == nil {
				return nil, http.StatusInsufficientStorage, errors.New("meatblobd unavailable or full")
			}
			targetStore = s.fallback
		}

		batchCtx, cancel := context.WithCancel(ctx)
		defer cancel()

		jobs := make(chan mealPassReq, len(remoteMisses))
		for _, b := range remoteMisses {
			jobs <- b
		}
		close(jobs)

		workers := min(len(remoteMisses), 6)
		var (
			mu       sync.Mutex
			wg       sync.WaitGroup
			firstErr error
		)
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for b := range jobs {
					if batchCtx.Err() != nil {
						return
					}
					pass, err := targetStore.ServeMealPass(batchCtx, b.SHA256, b.SizeBytes, b.ContentType)
					if err != nil && targetStore == s.store && s.fallback != nil && batchCtx.Err() == nil {
						log.Printf("primary mealpass (%s) failed for %s, falling back to %s: %v", s.store.Provider(), b.SHA256, s.fallback.Provider(), err)
						pass, err = s.fallback.ServeMealPass(batchCtx, b.SHA256, b.SizeBytes, b.ContentType)
					}
					mu.Lock()
					if err != nil {
						if firstErr == nil {
							firstErr = err
							cancel()
						}
						mu.Unlock()
						return
					}
					passes[b.SHA256] = pass
					mu.Unlock()
				}
			}()
		}
		wg.Wait()
		if firstErr != nil {
			return nil, http.StatusBadGateway, firstErr
		}
	}
	return passes, http.StatusOK, nil
}

func (s *Server) handleOrderUp(w http.ResponseWriter, r *http.Request) {
	orders, _, status, err := s.resolveOrders(r.Context(), []string{r.PathValue("sha256")})
	if err != nil {
		writeErrOrMsg(w, r, status, "orderup", err)
		return
	}
	sha, _ := meatblob.CleanSHA256(r.PathValue("sha256"))
	ord, ok := orders[sha]
	if !ok {
		writeErrMsg(w, r, http.StatusNotFound, "blob not found")
		return
	}
	writeJSON(w, r, http.StatusOK, ord)
}

func (s *Server) handleOrderUpBatch(w http.ResponseWriter, r *http.Request) {
	var req struct {
		SHA256s []string `json:"sha256s"`
	}
	if !decodeJSON(w, r, &req, maxBatchBodyBytes) {
		return
	}
	if len(req.SHA256s) == 0 || len(req.SHA256s) > 200 {
		writeErrMsg(w, r, http.StatusBadRequest, "sha256s must contain 1..200 hashes")
		return
	}
	orders, missing, status, err := s.resolveOrders(r.Context(), req.SHA256s)
	if err != nil {
		writeErrOrMsg(w, r, status, "orderup batch", err)
		return
	}
	writeJSON(w, r, http.StatusOK, map[string]any{
		"orders":  orders,
		"missing": missing,
	})
}

func (s *Server) resolveOrders(ctx context.Context, rawSHAs []string) (map[string]sellbourne.Order, []string, int, error) {
	seen := make(map[string]struct{}, len(rawSHAs))
	unique := make([]string, 0, len(rawSHAs))
	for _, raw := range rawSHAs {
		sha, ok := meatblob.CleanSHA256(raw)
		if !ok {
			return nil, nil, http.StatusBadRequest, errors.New("invalid sha256: " + raw)
		}
		if _, dup := seen[sha]; !dup {
			seen[sha] = struct{}{}
			unique = append(unique, sha)
		}
	}

	foundPrimary, err := s.db.GetBlobs(ctx, unique, s.store.Provider())
	if err != nil {
		return nil, nil, http.StatusInternalServerError, err
	}

	orders := make(map[string]sellbourne.Order, len(unique))
	if len(foundPrimary) > 0 {
		primOrders, err := s.store.OrderUpBatch(ctx, foundPrimary)
		if err == nil {
			orders = primOrders
		} else if s.fallback == nil {
			return nil, nil, http.StatusBadGateway, err
		}
	}

	var remaining []string
	for _, sha := range unique {
		if _, ok := orders[sha]; !ok {
			remaining = append(remaining, sha)
		}
	}
	if len(remaining) > 0 && s.fallback != nil {
		foundFallback, err := s.db.GetBlobs(ctx, remaining, s.fallback.Provider())
		if err != nil {
			return nil, nil, http.StatusInternalServerError, err
		}
		if len(foundFallback) > 0 {
			fbOrders, err := s.fallback.OrderUpBatch(ctx, foundFallback)
			if err != nil {
				return nil, nil, http.StatusBadGateway, err
			}
			for sha, ord := range fbOrders {
				orders[sha] = ord
			}
		}
	}

	missing := make([]string, 0)
	for _, sha := range unique {
		if _, ok := orders[sha]; !ok {
			missing = append(missing, sha)
		}
	}
	return orders, missing, http.StatusOK, nil
}

func (s *Server) commitItems(ctx context.Context, items []meatballmap.Item, blobs []meatballmap.BlobLocation) ([]meatballmap.Item, int, error) {
	for i := range items {
		if errMsg := validateItem(&items[i]); errMsg != "" {
			return nil, http.StatusBadRequest, errors.New(errMsg)
		}
	}
	if errMsg := s.validateBlobs(blobs); errMsg != "" {
		return nil, http.StatusBadRequest, errors.New(errMsg)
	}
	blobs = s.filterEvictedHotBlobs(ctx, blobs)
	created, err := s.db.CreateItemsBatch(ctx, items, blobs)
	if err != nil {
		return nil, http.StatusInternalServerError, err
	}
	if s.onCommit != nil {
		s.onCommit()
	}
	return created, http.StatusCreated, nil
}

func (s *Server) handleCreateItem(w http.ResponseWriter, r *http.Request) {
	var req struct {
		meatballmap.Item
		Blobs []meatballmap.BlobLocation `json:"blobs"`
	}
	if !decodeJSON(w, r, &req, maxSingleBodyBytes) {
		return
	}
	created, status, err := s.commitItems(r.Context(), []meatballmap.Item{req.Item}, req.Blobs)
	if err != nil {
		writeErrOrMsg(w, r, status, "create item", err)
		return
	}
	writeJSON(w, r, http.StatusCreated, created[0])
}

func (s *Server) handleCreateItemsBatch(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Items []meatballmap.Item         `json:"items"`
		Blobs []meatballmap.BlobLocation `json:"blobs"`
	}
	if !decodeJSON(w, r, &req, maxBatchBodyBytes) {
		return
	}
	if len(req.Items) == 0 || len(req.Items) > 100 {
		writeErrMsg(w, r, http.StatusBadRequest, "items must contain 1..100 entries")
		return
	}
	created, status, err := s.commitItems(r.Context(), req.Items, req.Blobs)
	if err != nil {
		writeErrOrMsg(w, r, status, "create items batch", err)
		return
	}
	resp := map[string]any{"items": created}
	if total, err := s.db.CountItems(r.Context(), req.Items[0].App); err == nil {
		resp["total_count"] = total
	}
	writeJSON(w, r, http.StatusCreated, resp)
}

func (s *Server) handleListItems(w http.ResponseWriter, r *http.Request) {
	app := r.URL.Query().Get("app")
	if app == "" {
		writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": "app query param required"})
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	cursor := r.URL.Query().Get("cursor")

	items, nextCursor, err := s.db.ListItems(r.Context(), app, cursor, limit)
	if err != nil {
		if errors.Is(err, meatballmap.ErrInvalidCursor) {
			writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		writeErr(w, r, http.StatusInternalServerError, "list items", err)
		return
	}
	resp := map[string]any{"items": items}
	if nextCursor != "" {
		resp["next_cursor"] = nextCursor
	}
	// Only compute full COUNT(*) on page 1; subsequent pages keep page 1's total_count.
	if cursor == "" {
		if total, err := s.db.CountItems(r.Context(), app); err == nil {
			resp["total_count"] = total
		}
	}
	writeJSON(w, r, http.StatusOK, resp)
}

func (s *Server) handleDeleteItem(w http.ResponseWriter, r *http.Request) {
	deleted, err := s.db.DeleteItem(r.Context(), r.PathValue("id"))
	if err != nil {
		writeErr(w, r, http.StatusInternalServerError, "delete item", err)
		return
	}
	if !deleted {
		writeJSON(w, r, http.StatusNotFound, map[string]string{"error": "item not found"})
		return
	}
	if s.onCommit != nil {
		s.onCommit()
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleDeleteItemsBatch(w http.ResponseWriter, r *http.Request) {
	var req struct {
		IDs []string `json:"ids"`
	}
	if !decodeJSON(w, r, &req, maxSingleBodyBytes) {
		return
	}
	if len(req.IDs) == 0 || len(req.IDs) > 200 {
		writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": "ids must contain 1..200 entries"})
		return
	}
	n, err := s.db.DeleteItemsBatch(r.Context(), req.IDs)
	if err != nil {
		writeErr(w, r, http.StatusInternalServerError, "delete items batch", err)
		return
	}
	if n > 0 && s.onCommit != nil {
		s.onCommit()
	}
	writeJSON(w, r, http.StatusOK, map[string]any{"deleted": n})
}

func (s *Server) handleUpdateItemTiers(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Updates []meatballmap.ItemTierUpdate `json:"updates"`
		Blobs   []meatballmap.BlobLocation   `json:"blobs"`
	}
	if !decodeJSON(w, r, &req, maxBatchBodyBytes) {
		return
	}
	if len(req.Updates) == 0 || len(req.Updates) > 100 {
		writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": "updates must contain 1..100 entries"})
		return
	}
	for i := range req.Updates {
		u := &req.Updates[i]
		if u.ID == "" {
			writeErrMsg(w, r, http.StatusBadRequest, "each update requires item id")
			return
		}
		if u.ThumbSHA256 == "" && u.DownsampledSHA256 == "" {
			writeErrMsg(w, r, http.StatusBadRequest, "each update requires thumb_sha256 or downsampled_sha256")
			return
		}
		if u.ThumbSHA256 != "" {
			sha, ok := meatblob.CleanSHA256(u.ThumbSHA256)
			if !ok {
				writeErrMsg(w, r, http.StatusBadRequest, "invalid thumb_sha256")
				return
			}
			u.ThumbSHA256 = sha
		}
		if u.DownsampledSHA256 != "" {
			sha, ok := meatblob.CleanSHA256(u.DownsampledSHA256)
			if !ok {
				writeErrMsg(w, r, http.StatusBadRequest, "invalid downsampled_sha256")
				return
			}
			u.DownsampledSHA256 = sha
		}
	}
	if errMsg := s.validateBlobs(req.Blobs); errMsg != "" {
		writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": errMsg})
		return
	}
	req.Blobs = s.filterEvictedHotBlobs(r.Context(), req.Blobs)

	updated, err := s.db.UpdateItemTiersBatch(r.Context(), req.Updates, req.Blobs)
	if err != nil {
		writeErr(w, r, http.StatusInternalServerError, "update item tiers batch", err)
		return
	}
	if updated > 0 && s.onCommit != nil {
		s.onCommit()
	}
	writeJSON(w, r, http.StatusOK, map[string]any{"updated": updated})
}

func validateItem(it *meatballmap.Item) string {
	sha, ok := meatblob.CleanSHA256(it.BlobSHA256)
	if !ok || it.App == "" || it.Kind == "" || it.Name == "" {
		return "app, kind, name, and valid blob_sha256 required"
	}
	it.BlobSHA256 = sha
	if it.ThumbSHA256 != "" {
		thumb, ok := meatblob.CleanSHA256(it.ThumbSHA256)
		if !ok {
			return "invalid thumb_sha256"
		}
		it.ThumbSHA256 = thumb
	}
	if it.DownsampledSHA256 != "" {
		down, ok := meatblob.CleanSHA256(it.DownsampledSHA256)
		if !ok {
			return "invalid downsampled_sha256"
		}
		it.DownsampledSHA256 = down
	}
	return ""
}

func (s *Server) validateBlobs(blobs []meatballmap.BlobLocation) string {
	primary := s.store.Provider()
	for i := range blobs {
		bSHA, ok := meatblob.CleanSHA256(blobs[i].SHA256)
		if !ok || blobs[i].RemoteID == "" {
			return "each blob requires valid sha256 and remote_id"
		}
		blobs[i].SHA256 = bSHA
		if blobs[i].Provider == "" {
			// meatblob remoteIDs always equal the 64-hex sha256; Google Drive file IDs never do.
			if primary == "meatblob" && !strings.EqualFold(blobs[i].RemoteID, bSHA) {
				blobs[i].Provider = "gdrive"
			} else {
				blobs[i].Provider = primary
			}
		} else {
			if blobs[i].Provider != "meatblob" && blobs[i].Provider != "gdrive" {
				return "unsupported blob provider"
			}
			if blobs[i].Provider == "meatblob" && !strings.EqualFold(blobs[i].RemoteID, bSHA) {
				return "meatblob remote_id must equal sha256"
			}
		}
		if blobs[i].Provider == "meatblob" {
			blobs[i].RemoteID = bSHA
		}
	}
	return ""
}

// filterEvictedHotBlobs prevents a stale MealPass.Existing commit from resurrecting a (sha, 'meatblob')
// SQLite row after maybeColdEvict deleted the file from meatblobd disk (0 overhead on normal new uploads).
func (s *Server) filterEvictedHotBlobs(ctx context.Context, blobs []meatballmap.BlobLocation) []meatballmap.BlobLocation {
	hot, ok := s.store.(hotFastStore)
	if !ok || s.fallback == nil || len(blobs) == 0 {
		return blobs
	}
	var hotSHAs []string
	for _, b := range blobs {
		if b.Provider == "meatblob" {
			hotSHAs = append(hotSHAs, b.SHA256)
		}
	}
	if len(hotSHAs) == 0 {
		return blobs
	}
	hasHot, err := s.db.GetBlobs(ctx, hotSHAs, "meatblob")
	if err != nil {
		return blobs
	}
	hasCold, err := s.db.GetBlobs(ctx, hotSHAs, s.fallback.Provider())
	if err != nil {
		return blobs
	}
	out := blobs[:0]
	for _, b := range blobs {
		if b.Provider == "meatblob" {
			_, inHot := hasHot[b.SHA256]
			_, inCold := hasCold[b.SHA256]
			// Post-eviction signature: already on gdrive, absent from meatblob in DB -> verify disk via HEAD.
			if !inHot && inCold {
				if exists, _, hErr := hot.HeadInternalBlob(ctx, b.SHA256); hErr == nil && !exists {
					continue
				}
			}
		}
		out = append(out, b)
	}
	return out
}

func writeErrMsg(w http.ResponseWriter, r *http.Request, status int, msg string) {
	writeJSON(w, r, status, map[string]string{"error": msg})
}

func writeErrOrMsg(w http.ResponseWriter, r *http.Request, status int, op string, err error) {
	if status >= 500 {
		writeErr(w, r, status, op, err)
		return
	}
	writeErrMsg(w, r, status, err.Error())
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	if err := json.NewDecoder(r.Body).Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSON(w, r, http.StatusRequestEntityTooLarge, map[string]string{"error": "request body too large"})
			return false
		}
		writeJSON(w, r, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return false
	}
	return true
}

func writeErr(w http.ResponseWriter, r *http.Request, status int, op string, err error) {
	log.Printf("%s %s [%s] %d: %v", r.Method, r.URL.Path, op, status, err)
	writeJSON(w, r, status, map[string]string{"error": err.Error()})
}

func writeJSON(w http.ResponseWriter, r *http.Request, status int, v any) {
	raw, err := json.Marshal(v)
	if err != nil {
		log.Printf("%s %s marshal error: %v", r.Method, r.URL.Path, err)
		http.Error(w, `{"error":"internal encode error"}`, http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if len(raw) >= gzipMinBytes && strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		var buf bytes.Buffer
		gw := gzipPool.Get().(*gzip.Writer)
		gw.Reset(&buf)
		_, wErr := gw.Write(raw)
		cErr := gw.Close()
		gw.Reset(io.Discard)
		gzipPool.Put(gw)
		if wErr == nil && cErr == nil {
			w.Header().Set("Content-Encoding", "gzip")
			w.Header().Set("Vary", "Accept-Encoding")
			w.WriteHeader(status)
			_, _ = w.Write(buf.Bytes())
			return
		}
	}
	w.WriteHeader(status)
	_, _ = w.Write(raw)
}
