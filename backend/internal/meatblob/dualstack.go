package meatblob

import (
	"context"
	"crypto/tls"
	"errors"
	"log"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
)

// DualStackConfig configures the unified HTTP/3 (QUIC BBRv3) + HTTP/2 (TCP BBR) server.
type DualStackConfig struct {
	ListenAddr       string
	CertFile         string
	KeyFile          string
	Handler          http.Handler
	EnablePMTUD      bool
	EnableBBR3       bool
	ExtraServer      *http.Server
	ExtraListener    net.Listener
	ExtraDescription string
	DevLogPrefix     string
}

// QUICConfig returns a QUIC configuration tuned for high-throughput media over mobile WANs:
// BBRv3 congestion control (via bompus/quic-go), 0-RTT safe reads, optional PMTUD,
// large stream/connection flow-control windows, and KeepAlivePeriod=0 (no radio wakeups).
func QUICConfig(enablePMTUD, enableBBR3 bool) *quic.Config {
	cc := quic.CongestionControlBBR3
	if !enableBBR3 {
		cc = quic.CongestionControlNewReno
	}
	initialPacketSize := uint16(0) // default 1280 bytes on public IP before PMTUD probes upward
	if !enablePMTUD {
		initialPacketSize = 1200 // Tailscale 1280-byte WireGuard tunnel safety floor
	}
	return &quic.Config{
		InitialPacketSize:              initialPacketSize,
		DisablePathMTUDiscovery:        !enablePMTUD,
		CongestionControl:              cc,
		Allow0RTT:                      true,
		InitialCongestionWindow:        10,
		InitialStreamReceiveWindow:     8 << 20,  // 8 MB (fits entire 8 MB chunk or full-res photo in 1 flight)
		MaxStreamReceiveWindow:         32 << 20, // 32 MB
		InitialConnectionReceiveWindow: 16 << 20, // 16 MB (fits 4x4 MB concurrent burst without stalls)
		MaxConnectionReceiveWindow:     64 << 20, // 64 MB
		MaxIncomingStreams:             256,
		KeepAlivePeriod:                0, // never wake mobile radios with server-initiated PINGs
		MaxIdleTimeout:                 3 * time.Minute,
	}
}

// reject0RTTMutations enforces RFC 8470 replay protection on 0-RTT connections:
// GET/HEAD proceed at 0-RTT; all mutating methods (POST/PUT/PATCH/DELETE) receive 425 Too Early.
func reject0RTTMutations(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS != nil && !r.TLS.HandshakeComplete && r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Retry-After", "1")
			writeJSONErr(w, http.StatusTooEarly, "0-rtt early data not allowed for mutating requests")
			return
		}
		next.ServeHTTP(w, r)
	})
}

// ListenAndServeDualStack synchronously binds all listeners and serves HTTP/3 (UDP QUIC BBRv3)
// + HTTP/2 (TCP TLS 1.3 with Alt-Svc advertisement) + optional internal loopback server, shutting all
// servers down concurrently on context cancel or fatal listener error.
func ListenAndServeDualStack(ctx context.Context, cfg DualStackConfig) error {
	prefix := cfg.DevLogPrefix
	if prefix == "" {
		prefix = "server"
	}
	safeHandler := reject0RTTMutations(cfg.Handler)

	errCh := make(chan error, 3)
	if cfg.ExtraServer != nil && cfg.ExtraListener != nil {
		go func() {
			if cfg.ExtraDescription != "" {
				log.Println(cfg.ExtraDescription)
			}
			if err := cfg.ExtraServer.Serve(cfg.ExtraListener); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- err
			}
		}()
	}

	var (
		tcpSrv  *http.Server
		h3Srv   *http3.Server
		udpConn *net.UDPConn
	)

	if cfg.CertFile != "" && cfg.KeyFile != "" {
		reloader, err := NewCertReloader(cfg.CertFile, cfg.KeyFile)
		if err != nil {
			if cfg.ExtraServer != nil {
				_ = cfg.ExtraServer.Close()
			}
			return err
		}

		tcpLn, err := net.Listen("tcp", cfg.ListenAddr)
		if err != nil {
			if cfg.ExtraServer != nil {
				_ = cfg.ExtraServer.Close()
			}
			return err
		}
		udpAddr, err := net.ResolveUDPAddr("udp", cfg.ListenAddr)
		if err != nil {
			_ = tcpLn.Close()
			if cfg.ExtraServer != nil {
				_ = cfg.ExtraServer.Close()
			}
			return err
		}
		udpConn, err = net.ListenUDP("udp", udpAddr)
		if err != nil {
			_ = tcpLn.Close()
			if cfg.ExtraServer != nil {
				_ = cfg.ExtraServer.Close()
			}
			return err
		}

		// TCP listener MUST only advertise h2/http/1.1 (RFC 9114 §3.1 forbids h3 over TCP ALPN).
		tcpTLS := &tls.Config{
			MinVersion:     tls.VersionTLS13,
			GetCertificate: reloader.GetCertificate,
			NextProtos:     []string{"h2", "http/1.1"},
		}
		// http3.Server configures NextProtos=["h3"] internally on its cloned TLSConfig.
		h3TLS := &tls.Config{
			MinVersion:     tls.VersionTLS13,
			GetCertificate: reloader.GetCertificate,
		}

		h3Srv = &http3.Server{
			Port:              udpAddr.Port, // ensures Alt-Svc: h3=":<port>" is emitted on request #1
			Handler:           safeHandler,
			TLSConfig:         h3TLS,
			QUICConfig:        QUICConfig(cfg.EnablePMTUD, cfg.EnableBBR3),
			ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout:       3 * time.Minute,
		}

		tcpHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_ = h3Srv.SetQUICHeaders(w.Header())
			safeHandler.ServeHTTP(w, r)
		})

		tcpSrv = &http.Server{
			Handler:   tcpHandler,
			TLSConfig: tcpTLS,
			HTTP2: &http.HTTP2Config{
				MaxConcurrentStreams:          256,
				MaxReadFrameSize:              1 << 20,
				MaxReceiveBufferPerStream:     2 << 20,
				MaxReceiveBufferPerConnection: 3 << 20,
			},
			ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout:       3 * time.Minute,
		}

		go func() {
			log.Printf("%s HTTP/3 (QUIC/UDP, bbr3=%v, pmtud=%v) listening on https://%s",
				prefix, cfg.EnableBBR3, cfg.EnablePMTUD, cfg.ListenAddr)
			if err := h3Srv.Serve(udpConn); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- err
			}
		}()
		go func() {
			log.Printf("%s HTTP/2 (TCP/TLS 1.3, BBR-tuned) listening on https://%s", prefix, cfg.ListenAddr)
			if err := tcpSrv.ServeTLS(tcpLn, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- err
			}
		}()
	} else {
		tcpLn, err := net.Listen("tcp", cfg.ListenAddr)
		if err != nil {
			if cfg.ExtraServer != nil {
				_ = cfg.ExtraServer.Close()
			}
			return err
		}
		log.Printf("WARNING: TLS cert/key not set; %s serving plaintext HTTP only on http://%s", prefix, cfg.ListenAddr)
		tcpSrv = &http.Server{
			Handler:           safeHandler,
			ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout:       3 * time.Minute,
		}
		go func() {
			if err := tcpSrv.Serve(tcpLn); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- err
			}
		}()
	}

	var fatalErr error
	select {
	case <-ctx.Done():
		log.Printf("%s shutting down gracefully...", prefix)
	case err := <-errCh:
		fatalErr = err
		log.Printf("%s listener fatal error: %v", prefix, err)
	}

	// Shut down all servers concurrently so idle HTTP/3 or HTTP/2 clients cannot starve other shutdowns.
	shutCtx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	var wg sync.WaitGroup
	if h3Srv != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = h3Srv.Shutdown(shutCtx)
		}()
	}
	if tcpSrv != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = tcpSrv.Shutdown(shutCtx)
		}()
	}
	if cfg.ExtraServer != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = cfg.ExtraServer.Shutdown(shutCtx)
		}()
	}
	wg.Wait()

	// http3.Server does not close a caller-supplied PacketConn.
	if udpConn != nil {
		_ = udpConn.Close()
	}
	return fatalErr
}
