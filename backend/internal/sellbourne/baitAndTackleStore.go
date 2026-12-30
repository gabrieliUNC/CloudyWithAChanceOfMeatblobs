package sellbourne

import (
	"context"
	"time"
)

type TackleBox struct {
	Provider string `json:"provider"`
	Id       string `json:"id"`
}

type MealPass struct {
	Provider  string     `json:"provider"`
	UploadURL string     `json:"upload_url,omitempty"`
	Existing  *TackleBox `json:"existing,omitempty"`
}

type Order struct {
	Provider    string            `json:"provider"`
	DownloadURL string            `json:"download_url"`
	Headers     map[string]string `json:"headers,omitempty"`
	ExpiresAt   time.Time         `json:"expires_at"`
}

type HealthStatus struct {
	Provider   string `json:"provider"`
	UsedBytes  int64  `json:"used_bytes"`
	TotalBytes int64  `json:"total_bytes"`
}

type BaitAndTackleStore interface {
	Provider() string
	ServeMealPass(ctx context.Context, sha256Hex string, sizeBytes int64, contentType string) (MealPass, error)
	OrderUp(ctx context.Context, remoteID string) (Order, error)
	OrderUpBatch(ctx context.Context, remoteIDs map[string]string) (map[string]Order, error)
	WaterTest(ctx context.Context) (HealthStatus, error)
}
