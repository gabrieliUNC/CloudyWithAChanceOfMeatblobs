package main

import (
	"context"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"cloudy/backend/internal/fldsmdfr"
	"cloudy/backend/internal/meatballmap"
	"cloudy/backend/internal/meatblob"
	"cloudy/backend/internal/mirror"
	"cloudy/backend/internal/sellbourne"
	"cloudy/backend/internal/sellbourne/gdrive"
	meatblobstore "cloudy/backend/internal/sellbourne/meatblob"
)

const defaultListenAddr = "127.0.0.1:8080"

func envInt64(key string, fallback int64) int64 {
	raw := os.Getenv(key)
	if raw == "" {
		return fallback
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v < 0 {
		log.Fatalf("invalid %s=%q: %v", key, raw, err)
	}
	return v
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: fldsmdfr <auth-gdrive|water-test|hydrate-cas|serve>")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	switch os.Args[1] {
	case "auth-gdrive":
		if err := gdrive.Auth(ctx); err != nil {
			log.Fatal(err)
		}
		fmt.Println("Token saved.")

	case "water-test":
		wtCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		if pub := os.Getenv("MEATBLOB_PUBLIC_URL"); pub != "" {
			mb, err := meatblobstore.NewStore(pub, envOr("MEATBLOB_INTERNAL_URL", "http://127.0.0.1:8081"), os.Getenv("MEATBLOB_SECRET"))
			if err != nil {
				log.Fatal(err)
			}
			status, err := mb.WaterTest(wtCtx)
			if err != nil {
				log.Fatal(err)
			}
			fmt.Printf("Provider: %s | Used: %.2f GB | Cap: %.2f GB\n",
				status.Provider, float64(status.UsedBytes)/1e9, float64(status.TotalBytes)/1e9)
			return
		}
		status, err := gdrive.WaterTestDirect(wtCtx)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("Provider: %s | Used: %.2f GB | Total: %.2f GB\n",
			status.Provider,
			float64(status.UsedBytes)/1e9,
			float64(status.TotalBytes)/1e9,
		)

	case "hydrate-cas":
		pub := os.Getenv("MEATBLOB_PUBLIC_URL")
		secret := os.Getenv("MEATBLOB_SECRET")
		if pub == "" || secret == "" {
			log.Fatal("MEATBLOB_PUBLIC_URL and MEATBLOB_SECRET must be set for hydrate-cas")
		}
		workers := 4
		if raw := os.Getenv("HYDRATE_WORKERS"); raw != "" {
			if n, err := strconv.Atoi(raw); err == nil && n > 0 {
				workers = n
			}
		}

		db, err := meatballmap.Open()
		if err != nil {
			log.Fatal(err)
		}
		defer func() { _ = db.Close() }()

		mb, err := meatblobstore.NewStore(pub, envOr("MEATBLOB_INTERNAL_URL", "http://127.0.0.1:8081"), secret)
		if err != nil {
			log.Fatal(err)
		}
		initCtx, cancelInit := context.WithTimeout(ctx, 30*time.Second)
		gd, err := gdrive.NewStore(initCtx)
		cancelInit()
		if err != nil {
			log.Fatal(err)
		}

		if err := mirror.HydrateCAS(ctx, db, mb, gd, workers); err != nil {
			log.Fatal(err)
		}

	case "serve":
		token := os.Getenv("FLDSMDFR_API_TOKEN")
		if token == "" {
			token = "dev-token"
			log.Println("FLDSMDFR_API_TOKEN not set; using default dev-token")
		}
		db, err := meatballmap.Open()
		if err != nil {
			log.Fatal(err)
		}
		defer func() {
			if err := db.Close(); err != nil {
				log.Printf("db close error: %v", err)
			}
		}()

		var (
			primary       sellbourne.BaitAndTackleStore
			fallback      sellbourne.BaitAndTackleStore
			mirrorW       *mirror.Worker
			blobStore     *meatblob.Store
			blobPublicMux http.Handler
			extraSrv      *http.Server
			extraLn       net.Listener
			extraDesc     string
		)

		sharedLimiter := meatblob.NewAuthFailLimiter()

		dataDir := os.Getenv("MEATBLOB_DATA_DIR")
		pub := os.Getenv("MEATBLOB_PUBLIC_URL")
		secret := os.Getenv("MEATBLOB_SECRET")

		if dataDir != "" {
			// Single-origin embedded CAS mode: /v1/* + /blobs/* served on one HTTP/3 BBRv3 + HTTP/2 connection!
			if pub == "" || secret == "" {
				log.Fatal("MEATBLOB_PUBLIC_URL and MEATBLOB_SECRET are required when MEATBLOB_DATA_DIR is set")
			}
			maxBytes := envInt64("MEATBLOB_MAX_BYTES", meatblob.DefaultHardCapBytes)
			reserveBytes := envInt64("MEATBLOB_OS_RESERVE_BYTES", meatblob.DefaultOSReserveBytes)
			ramCacheBytes := envInt64("MEATBLOB_RAM_CACHE_BYTES", meatblob.DefaultRAMCacheBytes)

			var err error
			blobStore, err = meatblob.OpenStore(meatblob.Config{
				RootDir:        dataDir,
				HardCapBytes:   maxBytes,
				OSReserveBytes: reserveBytes,
				RAMCacheBytes:  ramCacheBytes,
			})
			if err != nil {
				log.Fatalf("open embedded meatblob store: %v", err)
			}
			defer func() {
				if err := blobStore.Close(); err != nil {
					log.Printf("blob store close error: %v", err)
				}
			}()

			mbSrv := meatblob.NewServerWithAuth(blobStore, secret, token, sharedLimiter)
			blobPublicMux = mbSrv.PublicHandler()

			mb, err := meatblobstore.NewEmbeddedStore(pub, secret, blobStore)
			if err != nil {
				log.Fatalf("init embedded meatblob store: %v", err)
			}
			primary = mb

			st := blobStore.Stats()
			log.Printf("FLDSMDFR unified CAS dataplane mounted in-process: %s (used: %.2f GB / cap: %.2f GB, ram-thumb-cache: %d MB)",
				dataDir, float64(st.UsedBytes)/1e9, float64(st.EffectiveCapBytes)/1e9, ramCacheBytes>>20)

			if internalAddr := envOr("MEATBLOB_INTERNAL_ADDR", "127.0.0.1:8081"); internalAddr != "" {
				extraLn, err = net.Listen("tcp", internalAddr)
				if err != nil {
					log.Fatalf("listen internal %s: %v", internalAddr, err)
				}
				extraSrv = &http.Server{
					Handler:           mbSrv.InternalHandler(),
					ReadHeaderTimeout: 10 * time.Second,
					IdleTimeout:       120 * time.Second,
				}
				extraDesc = "FLDSMDFR internal CAS admin API listening on http://" + internalAddr
			}

			if os.Getenv("FLDSMDFR_DISABLE_GDRIVE_MIRROR") != "1" {
				initCtx, cancelInit := context.WithTimeout(ctx, 30*time.Second)
				gd, err := gdrive.NewStore(initCtx)
				cancelInit()
				if err != nil {
					log.Printf("WARNING: gdrive init failed (running meatblob-only until resolved): %v", err)
				} else {
					fallback = gd
					mirrorW = mirror.NewWorker(db, mb, gd)
				}
			}
		} else {
			initCtx, cancelInit := context.WithTimeout(ctx, 30*time.Second)
			gd, err := gdrive.NewStore(initCtx)
			cancelInit()
			if err != nil {
				log.Fatal(err)
			}
			primary = gd
			log.Println("FLDSMDFR primary dataplane: gdrive (set MEATBLOB_DATA_DIR to enable embedded meatblob)")
		}

		mirrorCtx, cancelMirror := context.WithCancel(ctx)
		defer cancelMirror()
		var mirrorDone chan struct{}
		if mirrorW != nil {
			mirrorDone = make(chan struct{})
			go func() {
				defer close(mirrorDone)
				mirrorW.Run(mirrorCtx)
			}()
		}

		var onMutate func()
		if mirrorW != nil {
			onMutate = mirrorW.Notify
		}

		apiSrv := fldsmdfr.NewTieredServerWithLimiter(primary, fallback, db, token, onMutate, sharedLimiter)
		var rootHandler http.Handler = apiSrv
		if blobPublicMux != nil {
			rootMux := http.NewServeMux()
			rootMux.Handle("/blobs/", blobPublicMux)
			rootMux.Handle("/", apiSrv)
			rootHandler = rootMux
		}

		listenAddr := envOr("FLDSMDFR_LISTEN_ADDR", defaultListenAddr)
		certFile := os.Getenv("FLDSMDFR_TLS_CERT")
		keyFile := os.Getenv("FLDSMDFR_TLS_KEY")
		enablePMTUD := os.Getenv("MEATBLOB_QUIC_PMTUD") != "0"
		enableBBR3 := os.Getenv("MEATBLOB_QUIC_BBR3") != "0"

		if certFile != "" && len(token) < 16 {
			log.Println("WARNING: FLDSMDFR_TLS_CERT is set with a short FLDSMDFR_API_TOKEN; use a 32-byte random token on public ports")
		}

		serveErr := meatblob.ListenAndServeDualStack(ctx, meatblob.DualStackConfig{
			ListenAddr:       listenAddr,
			CertFile:         certFile,
			KeyFile:          keyFile,
			Handler:          rootHandler,
			EnablePMTUD:      enablePMTUD,
			EnableBBR3:       enableBBR3,
			ExtraServer:      extraSrv,
			ExtraListener:    extraLn,
			ExtraDescription: extraDesc,
			DevLogPrefix:     "FLDSMDFR",
		})
		cancelMirror()
		if mirrorDone != nil {
			<-mirrorDone
		}
		if serveErr != nil {
			log.Fatal(serveErr)
		}

	default:
		log.Fatal("usage: fldsmdfr <auth-gdrive|water-test|hydrate-cas|serve>")
	}
}
