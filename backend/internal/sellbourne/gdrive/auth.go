package gdrive

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"

	"cloudy/backend/internal/meatballmap"
	"cloudy/backend/internal/sellbourne"
	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
	"google.golang.org/api/drive/v3"
	"google.golang.org/api/option"
)

func configPath(name string) (string, error) {
	dir, err := meatballmap.ConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, name), nil
}

func oauthConfig() (*oauth2.Config, error) {
	path, err := configPath("client_secret.json")
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return google.ConfigFromJSON(raw, drive.DriveFileScope)
}

func newDriveTransport() *http.Transport {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.MaxIdleConns = 32
	tr.MaxIdleConnsPerHost = 16
	tr.IdleConnTimeout = 90 * time.Second
	tr.TLSHandshakeTimeout = 10 * time.Second
	tr.ResponseHeaderTimeout = 20 * time.Second
	return tr
}

func writeTokenAtomic(path string, tok *oauth2.Token) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(tok, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".gdrive-token-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// persistingTokenSource wraps a ReuseTokenSource so any refreshed access/refresh token is atomically saved to disk.
type persistingTokenSource struct {
	mu           sync.Mutex
	base         oauth2.TokenSource
	path         string
	lastAccess   string
	lastRefresh  string
}

func (p *persistingTokenSource) Token() (*oauth2.Token, error) {
	tok, err := p.base.Token()
	if err != nil {
		return nil, err
	}
	p.mu.Lock()
	changed := tok.AccessToken != p.lastAccess || tok.RefreshToken != p.lastRefresh
	if changed {
		p.lastAccess = tok.AccessToken
		p.lastRefresh = tok.RefreshToken
	}
	p.mu.Unlock()

	if changed {
		if err := writeTokenAtomic(p.path, tok); err != nil {
			log.Printf("warning: failed to persist refreshed gdrive token: %v", err)
		}
	}
	return tok, nil
}

func Auth(ctx context.Context) error {
	cfg, err := oauthConfig()
	if err != nil {
		return err
	}
	cfg.RedirectURL = "http://127.0.0.1:8085/callback"

	ln, err := net.Listen("tcp", "127.0.0.1:8085")
	if err != nil {
		return err
	}
	defer ln.Close()

	var b [16]byte
	_, _ = rand.Read(b[:])
	state := hex.EncodeToString(b[:])
	codeCh := make(chan string, 1)
	errCh := make(chan error, 1)

	mux := http.NewServeMux()
	mux.HandleFunc("/callback", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("state") != state {
			http.Error(w, "invalid state", http.StatusBadRequest)
			return
		}
		if oauthErr := r.URL.Query().Get("error"); oauthErr != "" {
			http.Error(w, "oauth error: "+oauthErr, http.StatusBadRequest)
			select {
			case errCh <- fmt.Errorf("oauth error: %s", oauthErr):
			default:
			}
			return
		}
		code := r.URL.Query().Get("code")
		if code == "" {
			http.Error(w, "missing code", http.StatusBadRequest)
			return
		}
		fmt.Fprintln(w, "Auth complete! You can close this tab.")
		select {
		case codeCh <- code:
		default:
		}
	})

	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	defer srv.Close()

	url := cfg.AuthCodeURL(state, oauth2.AccessTypeOffline, oauth2.SetAuthURLParam("prompt", "consent"))
	fmt.Printf("Open this URL:\n%s\n", url)

	var code string
	select {
	case code = <-codeCh:
	case err := <-errCh:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}

	tok, err := cfg.Exchange(ctx, code)
	if err != nil {
		return err
	}
	tokenPath, err := configPath("gdrive-token.json")
	if err != nil {
		return err
	}
	return writeTokenAtomic(tokenPath, tok)
}

func spawnGlacier(ctx context.Context) (*drive.Service, *http.Client, oauth2.TokenSource, error) {
	cfg, err := oauthConfig()
	if err != nil {
		return nil, nil, nil, err
	}
	tokenPath, err := configPath("gdrive-token.json")
	if err != nil {
		return nil, nil, nil, err
	}
	raw, err := os.ReadFile(tokenPath)
	if err != nil {
		return nil, nil, nil, err
	}
	var tok oauth2.Token
	if err := json.Unmarshal(raw, &tok); err != nil {
		return nil, nil, nil, err
	}

	baseTransport := newDriveTransport()
	// Bound OAuth refresh calls to 15s so a stalled TCP connection never deadlocks TokenSource.
	oauthClient := &http.Client{Transport: baseTransport, Timeout: 15 * time.Second}
	oauthCtx := context.WithValue(context.Background(), oauth2.HTTPClient, oauthClient)

	// Refresh 5 minutes early so OrderUp never hands iOS a token about to expire mid-download.
	reuseTS := oauth2.ReuseTokenSourceWithExpiry(&tok, cfg.TokenSource(oauthCtx, &tok), 5*time.Minute)
	ts := &persistingTokenSource{
		base:        reuseTS,
		path:        tokenPath,
		lastAccess:  tok.AccessToken,
		lastRefresh: tok.RefreshToken,
	}

	client := &http.Client{
		Timeout: 30 * time.Second,
		Transport: &oauth2.Transport{
			Base:   baseTransport,
			Source: ts,
		},
	}
	svc, err := drive.NewService(ctx, option.WithHTTPClient(client))
	return svc, client, ts, err
}

// WaterTestDirect runs a lightweight quota check without preloading Drive shard folders.
func WaterTestDirect(ctx context.Context) (sellbourne.HealthStatus, error) {
	svc, _, _, err := spawnGlacier(ctx)
	if err != nil {
		return sellbourne.HealthStatus{}, err
	}
	about, err := svc.About.Get().Fields("storageQuota").Context(ctx).Do()
	if err != nil {
		return sellbourne.HealthStatus{}, err
	}
	return sellbourne.HealthStatus{
		Provider:   "gdrive",
		UsedBytes:  about.StorageQuota.UsageInDrive,
		TotalBytes: about.StorageQuota.Limit,
	}, nil
}
