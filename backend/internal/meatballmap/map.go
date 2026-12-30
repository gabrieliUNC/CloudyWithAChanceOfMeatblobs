package meatballmap

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

var ErrInvalidCursor = errors.New("invalid cursor")

// ConfigDir returns the metadata/auth config directory (creating it if needed).
func ConfigDir() (string, error) {
	dir := os.Getenv("FLDSMDFR_CONFIG_DIR")
	if dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		dir = filepath.Join(home, ".config", "fldsmdfr")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	return dir, nil
}

func dbPath() (string, error) {
	dir, err := ConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "meatballmap.db"), nil
}

func inPlaceholders(n int) string {
	p := strings.Repeat("?,", n)
	return p[:len(p)-1]
}

func insertBlobLocationsTx(ctx context.Context, tx *sql.Tx, blobs []BlobLocation) error {
	if len(blobs) == 0 {
		return nil
	}
	stmt, err := tx.PrepareContext(ctx,
		`INSERT OR IGNORE INTO blob_locations (sha256, provider, remote_id, size_bytes) VALUES (?, ?, ?, ?)`,
	)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, b := range blobs {
		if _, err := stmt.ExecContext(ctx, b.SHA256, b.Provider, b.RemoteID, b.SizeBytes); err != nil {
			return err
		}
	}
	return nil
}

const schema = `
CREATE TABLE IF NOT EXISTS blob_locations (
	sha256     TEXT NOT NULL,
	provider   TEXT NOT NULL,
	remote_id  TEXT NOT NULL,
	size_bytes INTEGER NOT NULL,
	created_at TEXT NOT NULL DEFAULT (datetime('now')),
	PRIMARY KEY (sha256, provider)
);

CREATE TABLE IF NOT EXISTS items (
	id                 TEXT PRIMARY KEY,
	app                TEXT NOT NULL,
	kind               TEXT NOT NULL,
	blob_sha256        TEXT NOT NULL,
	thumb_sha256       TEXT NOT NULL DEFAULT '',
	downsampled_sha256 TEXT NOT NULL DEFAULT '',
	name               TEXT NOT NULL,
	mime_type          TEXT NOT NULL,
	size_bytes         INTEGER NOT NULL,
	sort_time          TEXT NOT NULL,
	metadata_json      TEXT NOT NULL DEFAULT '{}',
	deleted_at         TEXT,
	created_at         TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE INDEX IF NOT EXISTS idx_items_app_sort
	ON items(app, sort_time DESC, id DESC) WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_items_app_blob
	ON items(app, blob_sha256) WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_blob_locations_provider_created
	ON blob_locations(provider, created_at ASC, sha256 ASC);

CREATE INDEX IF NOT EXISTS idx_items_blob_sort
	ON items(blob_sha256, sort_time ASC) WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_items_downsampled_sort
	ON items(downsampled_sha256, sort_time ASC) WHERE deleted_at IS NULL AND downsampled_sha256 != '';
`

type BlobLocation struct {
	SHA256    string `json:"sha256"`
	Provider  string `json:"provider,omitempty"`
	RemoteID  string `json:"remote_id"`
	SizeBytes int64  `json:"size_bytes"`
	CreatedAt string `json:"-"`
}

type Item struct {
	ID                string `json:"id"`
	App               string `json:"app"`
	Kind              string `json:"kind"`
	BlobSHA256        string `json:"blob_sha256"`
	ThumbSHA256       string `json:"thumb_sha256,omitempty"`
	DownsampledSHA256 string `json:"downsampled_sha256,omitempty"`
	Name              string `json:"name"`
	MimeType          string `json:"mime_type"`
	SizeBytes         int64  `json:"size_bytes"`
	SortTime          string `json:"sort_time"`
	MetadataJSON      string `json:"metadata_json"`
	CreatedAt         string `json:"created_at"`
}

type ItemTierUpdate struct {
	ID                string `json:"id"`
	ThumbSHA256       string `json:"thumb_sha256,omitempty"`
	DownsampledSHA256 string `json:"downsampled_sha256,omitempty"`
}

type Map struct {
	db   *sql.DB
	path string
}

func Open() (*Map, error) {
	path, err := dbPath()
	if err != nil {
		return nil, err
	}
	// Apply PRAGMAs per-connection via URI DSN and use IMMEDIATE write locks to eliminate SQLITE_BUSY lock-upgrade errors.
	dsn := (&url.URL{
		Scheme: "file",
		Path:   path,
		RawQuery: "_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)" +
			"&_pragma=synchronous(NORMAL)&_pragma=cache_size(-16000)" +
			"&_pragma=temp_store(MEMORY)&_pragma=journal_size_limit(67108864)" +
			"&_txlock=immediate",
	}).String()

	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	// Single pooled writer connection prevents SQLITE_BUSY contention and keeps one warm 16 MB page cache.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)

	if err := migrateItemsSchema(db); err != nil {
		db.Close()
		return nil, err
	}
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, err
	}
	return &Map{db: db, path: path}, nil
}

// migrateItemsSchema adds downsampled_sha256 to pre-existing DBs before schema indexes run.
func migrateItemsSchema(db *sql.DB) error {
	var itemsTableExists int
	if err := db.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='items'`).Scan(&itemsTableExists); err != nil {
		return err
	}
	if itemsTableExists == 0 {
		return nil
	}
	rows, err := db.Query(`PRAGMA table_info(items)`)
	if err != nil {
		return err
	}
	hasDownsampled := false
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
			rows.Close()
			return err
		}
		if name == "downsampled_sha256" {
			hasDownsampled = true
			break
		}
	}
	_ = rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if !hasDownsampled {
		if _, err := db.Exec(`ALTER TABLE items ADD COLUMN downsampled_sha256 TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	return nil
}

func (m *Map) Ping(ctx context.Context) error {
	return m.db.PingContext(ctx)
}

func (m *Map) Close() error {
	_, _ = m.db.Exec(`PRAGMA optimize; PRAGMA wal_checkpoint(TRUNCATE);`)
	return m.db.Close()
}

func (m *Map) GetBlob(ctx context.Context, sha256Hex, provider string) (string, bool, error) {
	var remoteID string
	err := m.db.QueryRowContext(ctx,
		`SELECT remote_id FROM blob_locations WHERE sha256 = ? AND provider = ?`,
		sha256Hex, provider,
	).Scan(&remoteID)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	return remoteID, err == nil, err
}

func (m *Map) GetBlobs(ctx context.Context, sha256s []string, provider string) (map[string]string, error) {
	out := make(map[string]string, len(sha256s))
	if len(sha256s) == 0 {
		return out, nil
	}

	args := make([]any, 0, len(sha256s)+1)
	args = append(args, provider)
	for _, s := range sha256s {
		args = append(args, s)
	}

	rows, err := m.db.QueryContext(ctx,
		`SELECT sha256, remote_id FROM blob_locations WHERE provider = ? AND sha256 IN (`+inPlaceholders(len(sha256s))+`)`,
		args...,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	for rows.Next() {
		var sha, remoteID string
		if err := rows.Scan(&sha, &remoteID); err != nil {
			return nil, err
		}
		out[sha] = remoteID
	}
	return out, rows.Err()
}

func (m *Map) CreateItem(ctx context.Context, it Item, blobs []BlobLocation) (Item, error) {
	created, err := m.CreateItemsBatch(ctx, []Item{it}, blobs)
	if err != nil {
		return Item{}, err
	}
	return created[0], nil
}

func (m *Map) CreateItemsBatch(ctx context.Context, items []Item, blobs []BlobLocation) ([]Item, error) {
	tx, err := m.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()

	if err := insertBlobLocationsTx(ctx, tx, blobs); err != nil {
		return nil, err
	}

	insertStmt, err := tx.PrepareContext(ctx,
		`INSERT OR IGNORE INTO items (id, app, kind, blob_sha256, thumb_sha256, downsampled_sha256, name, mime_type, size_bytes, sort_time, metadata_json, created_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
	)
	if err != nil {
		return nil, err
	}
	defer insertStmt.Close()

	var selectStmt *sql.Stmt
	defer func() {
		if selectStmt != nil {
			selectStmt.Close()
		}
	}()

	out := make([]Item, 0, len(items))
	now := time.Now().UTC()
	nowRFC := now.Format(time.RFC3339)
	nowSQL := now.Format("2006-01-02 15:04:05")

	for _, it := range items {
		if it.ID == "" {
			var b [16]byte
			_, _ = rand.Read(b[:])
			it.ID = hex.EncodeToString(b[:])
		}
		if it.SortTime == "" {
			it.SortTime = nowRFC
		}
		if it.MetadataJSON == "" {
			it.MetadataJSON = "{}"
		}
		it.CreatedAt = nowSQL

		res, err := insertStmt.ExecContext(ctx,
			it.ID, it.App, it.Kind, it.BlobSHA256, it.ThumbSHA256, it.DownsampledSHA256,
			it.Name, it.MimeType, it.SizeBytes, it.SortTime, it.MetadataJSON, it.CreatedAt,
		)
		if err != nil {
			return nil, err
		}
		// Fast path: row inserted cleanly — skip redundant SELECT round-trip.
		if n, err := res.RowsAffected(); err == nil && n == 1 {
			out = append(out, it)
			continue
		}

		// Duplicate (app, blob_sha256): return the existing canonical item.
		if selectStmt == nil {
			selectStmt, err = tx.PrepareContext(ctx,
				`SELECT id, app, kind, blob_sha256, thumb_sha256, downsampled_sha256, name, mime_type, size_bytes, sort_time, metadata_json, created_at
				 FROM items WHERE app = ? AND blob_sha256 = ? AND deleted_at IS NULL`,
			)
			if err != nil {
				return nil, err
			}
		}
		var saved Item
		if err := selectStmt.QueryRowContext(ctx, it.App, it.BlobSHA256).Scan(
			&saved.ID, &saved.App, &saved.Kind, &saved.BlobSHA256, &saved.ThumbSHA256, &saved.DownsampledSHA256,
			&saved.Name, &saved.MimeType, &saved.SizeBytes, &saved.SortTime, &saved.MetadataJSON, &saved.CreatedAt,
		); err != nil {
			return nil, err
		}
		out = append(out, saved)
	}

	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return out, nil
}

func (m *Map) CountItems(ctx context.Context, app string) (int64, error) {
	var total int64
	err := m.db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM items WHERE app = ? AND deleted_at IS NULL`,
		app,
	).Scan(&total)
	return total, err
}

func (m *Map) ListItems(ctx context.Context, app, cursor string, limit int) ([]Item, string, error) {
	if limit <= 0 {
		limit = 50
	} else if limit > 500 {
		limit = 500
	}

	var (
		rows *sql.Rows
		err  error
	)
	if cursor == "" {
		rows, err = m.db.QueryContext(ctx,
			`SELECT id, app, kind, blob_sha256, thumb_sha256, downsampled_sha256, name, mime_type, size_bytes, sort_time, metadata_json, created_at
			 FROM items
			 WHERE app = ? AND deleted_at IS NULL
			 ORDER BY sort_time DESC, id DESC
			 LIMIT ?`,
			app, limit+1,
		)
	} else {
		curTime, curID, ok := strings.Cut(cursor, "|")
		if !ok || curTime == "" || curID == "" {
			return nil, "", ErrInvalidCursor
		}
		// Row-value tuple seek uses idx_items_app_sort directly in O(log N + limit) instead of rescanning from row 0.
		rows, err = m.db.QueryContext(ctx,
			`SELECT id, app, kind, blob_sha256, thumb_sha256, downsampled_sha256, name, mime_type, size_bytes, sort_time, metadata_json, created_at
			 FROM items
			 WHERE app = ? AND deleted_at IS NULL
			   AND (sort_time, id) < (?, ?)
			 ORDER BY sort_time DESC, id DESC
			 LIMIT ?`,
			app, curTime, curID, limit+1,
		)
	}
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()

	out := make([]Item, 0, limit)
	for rows.Next() {
		var it Item
		if err := rows.Scan(&it.ID, &it.App, &it.Kind, &it.BlobSHA256, &it.ThumbSHA256, &it.DownsampledSHA256, &it.Name, &it.MimeType, &it.SizeBytes, &it.SortTime, &it.MetadataJSON, &it.CreatedAt); err != nil {
			return nil, "", err
		}
		out = append(out, it)
	}
	if err := rows.Err(); err != nil {
		return nil, "", err
	}

	var nextCursor string
	if len(out) > limit {
		out = out[:limit]
		last := out[len(out)-1]
		nextCursor = last.SortTime + "|" + last.ID
	}
	return out, nextCursor, nil
}

func (m *Map) DeleteItem(ctx context.Context, id string) (bool, error) {
	res, err := m.db.ExecContext(ctx,
		`UPDATE items SET deleted_at = datetime('now') WHERE id = ? AND deleted_at IS NULL`,
		id,
	)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func (m *Map) DeleteItemsBatch(ctx context.Context, ids []string) (int64, error) {
	if len(ids) == 0 {
		return 0, nil
	}
	args := make([]any, len(ids))
	for i, id := range ids {
		args[i] = id
	}
	res, err := m.db.ExecContext(ctx,
		`UPDATE items SET deleted_at = datetime('now') WHERE deleted_at IS NULL AND id IN (`+inPlaceholders(len(ids))+`)`,
		args...,
	)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// UpdateItemTiersBatch attaches downsampled_sha256 and/or updated thumb_sha256 to existing active items
// and records any newly uploaded tier blobs in blob_locations inside one transaction.
func (m *Map) UpdateItemTiersBatch(ctx context.Context, updates []ItemTierUpdate, blobs []BlobLocation) (int64, error) {
	tx, err := m.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	if err := insertBlobLocationsTx(ctx, tx, blobs); err != nil {
		return 0, err
	}

	updStmt, err := tx.PrepareContext(ctx,
		`UPDATE items
		 SET downsampled_sha256 = CASE WHEN ? != '' THEN ? ELSE downsampled_sha256 END,
		     thumb_sha256       = CASE WHEN ? != '' THEN ? ELSE thumb_sha256 END
		 WHERE id = ? AND deleted_at IS NULL`,
	)
	if err != nil {
		return 0, err
	}
	defer updStmt.Close()

	var updated int64
	for _, u := range updates {
		res, err := updStmt.ExecContext(ctx, u.DownsampledSHA256, u.DownsampledSHA256, u.ThumbSHA256, u.ThumbSHA256, u.ID)
		if err != nil {
			return 0, err
		}
		if n, err := res.RowsAffected(); err == nil {
			updated += n
		}
	}

	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return updated, nil
}

func (m *Map) AddBlobLocation(ctx context.Context, b BlobLocation) error {
	_, err := m.db.ExecContext(ctx,
		`INSERT OR IGNORE INTO blob_locations (sha256, provider, remote_id, size_bytes) VALUES (?, ?, ?, ?)`,
		b.SHA256, b.Provider, b.RemoteID, b.SizeBytes,
	)
	return err
}

// DeleteBlobLocationIfMirrored atomically removes hotProvider ONLY if coldProvider is confirmed present.
func (m *Map) DeleteBlobLocationIfMirrored(ctx context.Context, sha256Hex, hotProvider, coldProvider string) (bool, error) {
	res, err := m.db.ExecContext(ctx,
		`DELETE FROM blob_locations
		 WHERE sha256 = ? AND provider = ?
		   AND EXISTS (SELECT 1 FROM blob_locations WHERE sha256 = ? AND provider = ?)`,
		sha256Hex, hotProvider, sha256Hex, coldProvider,
	)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// ListBlobsMissingProvider returns blobs present on haveProvider lacking missingProvider.
func (m *Map) ListBlobsMissingProvider(ctx context.Context, haveProvider, missingProvider string, limit int) ([]BlobLocation, error) {
	return m.ListBlobsMissingProviderAfter(ctx, haveProvider, missingProvider, "", "", limit)
}

// ListBlobsMissingProviderAfter supports O(log N) keyset pagination past failed/backed-off SHAs (zero infinite loops).
func (m *Map) ListBlobsMissingProviderAfter(ctx context.Context, haveProvider, missingProvider, afterCreatedAt, afterSHA string, limit int) ([]BlobLocation, error) {
	if limit <= 0 {
		limit = 32
	}
	var (
		rows *sql.Rows
		err  error
	)
	if afterCreatedAt == "" && afterSHA == "" {
		rows, err = m.db.QueryContext(ctx,
			`SELECT b.sha256, b.provider, b.remote_id, b.size_bytes, b.created_at
			 FROM blob_locations b
			 WHERE b.provider = ?
			   AND NOT EXISTS (
			     SELECT 1 FROM blob_locations m
			     WHERE m.sha256 = b.sha256 AND m.provider = ?
			   )
			 ORDER BY b.created_at ASC, b.sha256 ASC
			 LIMIT ?`,
			haveProvider, missingProvider, limit,
		)
	} else {
		rows, err = m.db.QueryContext(ctx,
			`SELECT b.sha256, b.provider, b.remote_id, b.size_bytes, b.created_at
			 FROM blob_locations b
			 WHERE b.provider = ?
			   AND (b.created_at, b.sha256) > (?, ?)
			   AND NOT EXISTS (
			     SELECT 1 FROM blob_locations m
			     WHERE m.sha256 = b.sha256 AND m.provider = ?
			   )
			 ORDER BY b.created_at ASC, b.sha256 ASC
			 LIMIT ?`,
			haveProvider, afterCreatedAt, afterSHA, missingProvider, limit,
		)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []BlobLocation
	for rows.Next() {
		var b BlobLocation
		if err := rows.Scan(&b.SHA256, &b.Provider, &b.RemoteID, &b.SizeBytes, &b.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

func (m *Map) CountBlobsMissingProvider(ctx context.Context, haveProvider, missingProvider string) (int64, error) {
	var total int64
	err := m.db.QueryRowContext(ctx,
		`SELECT COUNT(*)
		 FROM blob_locations b
		 WHERE b.provider = ?
		   AND NOT EXISTS (
		     SELECT 1 FROM blob_locations m
		     WHERE m.sha256 = b.sha256 AND m.provider = ?
		   )`,
		haveProvider, missingProvider,
	).Scan(&total)
	return total, err
}

// ListColdEvictableBlobs returns blobs larger than minSizeBytes confirmed on BOTH hotProvider and coldProvider,
// prioritizing deleted/unreferenced blobs first, then heavy active originals, then downsampled viewer copies (never evicts thumbnails).
func (m *Map) ListColdEvictableBlobs(ctx context.Context, hotProvider, coldProvider string, minSizeBytes int64, limit int) ([]BlobLocation, error) {
	if limit <= 0 {
		limit = 64
	}
	rows, err := m.db.QueryContext(ctx,
		`SELECT h.sha256, h.provider, h.remote_id, h.size_bytes
		 FROM blob_locations h
		 INNER JOIN blob_locations c ON c.sha256 = h.sha256 AND c.provider = ?
		 LEFT JOIN items io ON io.blob_sha256 = h.sha256 AND io.deleted_at IS NULL
		 LEFT JOIN items id ON id.downsampled_sha256 = h.sha256 AND id.deleted_at IS NULL AND id.downsampled_sha256 != ''
		 WHERE h.provider = ? AND h.size_bytes > ?
		 GROUP BY h.sha256
		 ORDER BY CASE
		            WHEN MIN(io.sort_time) IS NULL AND MIN(id.sort_time) IS NULL THEN 0
		            WHEN MIN(io.sort_time) IS NOT NULL THEN 1
		            ELSE 2
		          END ASC,
		          COALESCE(MIN(io.sort_time), MIN(id.sort_time), h.created_at) ASC
		 LIMIT ?`,
		coldProvider, hotProvider, minSizeBytes, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []BlobLocation
	for rows.Next() {
		var b BlobLocation
		if err := rows.Scan(&b.SHA256, &b.Provider, &b.RemoteID, &b.SizeBytes); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

// BackupTo writes a clean online SQLite snapshot using a separate read-only WAL connection
// so VACUUM INTO never stalls live HTTP reads or writes on m.db (MaxOpenConns=1).
func (m *Map) BackupTo(ctx context.Context, destPath string) error {
	_ = os.Remove(destPath)
	roDSN := (&url.URL{
		Scheme:   "file",
		Path:     m.path,
		RawQuery: "mode=ro&_pragma=busy_timeout(5000)",
	}).String()
	roDB, err := sql.Open("sqlite", roDSN)
	if err != nil {
		return err
	}
	defer roDB.Close()
	roDB.SetMaxOpenConns(1)
	_, err = roDB.ExecContext(ctx, `VACUUM INTO ?`, destPath)
	return err
}
