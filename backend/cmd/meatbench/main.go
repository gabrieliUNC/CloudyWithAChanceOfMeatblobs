package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"cloudy/backend/internal/meatblob"
	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
	"github.com/quic-go/quic-go/qlog"
	"github.com/quic-go/quic-go/qlogwriter"
)

type quicTelemetry struct {
	mu           sync.Mutex
	conns        int
	sent         int64
	recv         int64
	recv1RTT     int64
	maxPN1RTT    int64
	recvBytes    int64
	upLost       int64
	dropped      int64
	ptoEvents    int64
	minRTT       time.Duration
	smoothedRTT  time.Duration
	latestRTT    time.Duration
	maxMTU       int
	closeReasons []string
}

func (t *quicTelemetry) AddProducer() qlogwriter.Recorder { return t }
func (t *quicTelemetry) Close() error                     { return nil }

func (t *quicTelemetry) RecordEvent(ev qlogwriter.Event) {
	t.mu.Lock()
	defer t.mu.Unlock()
	switch e := ev.(type) {
	case qlog.PacketSent:
		t.sent++
	case qlog.PacketReceived:
		t.recv++
		t.recvBytes += int64(e.Raw.Length)
		if e.Header.PacketType == qlog.PacketType1RTT {
			t.recv1RTT++
			pn := int64(e.Header.PacketNumber)
			if pn > t.maxPN1RTT {
				t.maxPN1RTT = pn
			}
		}
	case qlog.PacketLost:
		if !e.IsMTUProbePacket {
			t.upLost++
		}
	case qlog.PacketDropped:
		t.dropped++
	case qlog.PTOCountUpdated:
		if e.PTOCount > 0 {
			t.ptoEvents++
		}
	case qlog.MTUUpdated:
		if e.Value > t.maxMTU {
			t.maxMTU = e.Value
		}
	case qlog.MetricsUpdated:
		if e.MinRTT > 0 {
			t.minRTT = e.MinRTT
		}
		if e.SmoothedRTT > 0 {
			t.smoothedRTT = e.SmoothedRTT
		}
		if e.LatestRTT > 0 {
			t.latestRTT = e.LatestRTT
		}
	case qlog.ConnectionClosed:
		t.closeReasons = append(t.closeReasons, string(e.Trigger))
	}
}

func (t *quicTelemetry) PrintSummary() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.conns == 0 {
		return
	}
	var downLost int64
	var downLossPct float64
	if t.maxPN1RTT > 0 && t.recv1RTT > 0 {
		expected := t.maxPN1RTT + 1
		if expected > t.recv1RTT {
			downLost = expected - t.recv1RTT
			downLossPct = float64(downLost) * 100 / float64(expected)
		}
	}
	var avgPkt int64
	if t.recv > 0 {
		avgPkt = t.recvBytes / t.recv
	}
	fmt.Printf("--- QUIC Wire Telemetry (BBRv3) ---\n")
	fmt.Printf("  conns=%d  sent=%d  recv=%d (1-RTT=%d, maxPN=%d, avgPkt=%dB)\n",
		t.conns, t.sent, t.recv, t.recv1RTT, t.maxPN1RTT, avgPkt)
	fmt.Printf("  down_lost=%d (%.2f%%)  up_lost=%d  dropped=%d  pto_events=%d  max_mtu=%d\n",
		downLost, downLossPct, t.upLost, t.dropped, t.ptoEvents, t.maxMTU)
	fmt.Printf("  min_rtt=%.1f ms  smoothed_rtt=%.1f ms  latest_rtt=%.1f ms",
		ms(t.minRTT), ms(t.smoothedRTT), ms(t.latestRTT))
	if len(t.closeReasons) > 0 {
		fmt.Printf("  closes=%v", t.closeReasons)
	}
	fmt.Println()
}

type itemsPage struct {
	Items []itemRec `json:"items"`
}

type itemRec struct {
	ID                string `json:"id"`
	Kind              string `json:"kind"`
	BlobSHA256        string `json:"blob_sha256"`
	ThumbSHA256       string `json:"thumb_sha256"`
	DownsampledSHA256 string `json:"downsampled_sha256"`
	SizeBytes         int64  `json:"size_bytes"`
	Name              string `json:"name"`
}

type orderResp struct {
	Orders map[string]struct {
		Provider    string            `json:"provider"`
		DownloadURL string            `json:"download_url"`
		Headers     map[string]string `json:"headers"`
	} `json:"orders"`
}

func main() {
	baseURL := flag.String("url", "https://your-server.example.com", "Unified FLDSMDFR + CAS origin URL")
	blobURL := flag.String("blob-url", "", "optional separate meatblobd URL (defaults to -url single origin)")
	internalURL := flag.String("internal-url", "", "optional meatblobd internal URL for auto-cleanup (e.g. http://127.0.0.1:8081)")
	token := flag.String("token", os.Getenv("FLDSMDFR_API_TOKEN"), "FLDSMDFR API bearer token (for read-only library benchmarks)")
	secret := flag.String("secret", os.Getenv("MEATBLOB_SECRET"), "meatblobd HMAC secret (optional, enables synthetic upload+download benchmark)")
	uploadMB := flag.Int("upload-mb", 32, "synthetic upload/download payload size in MB when -secret is set")
	flag.Parse()

	origin := strings.TrimRight(*baseURL, "/")
	dataOrigin := origin
	if *blobURL != "" {
		dataOrigin = strings.TrimRight(*blobURL, "/")
	}

	h2Client := newH2Client()
	telemetry := &quicTelemetry{}
	h3Client, h3Close := newH3Client(telemetry)
	defer h3Close()

	fmt.Printf("=== meatbench (HTTP/3 BBRv3 vs HTTP/2 TCP BBR) -> %s ===\n\n", origin)

	probeEndpoint("Control Plane HTTP/2 (/healthz)", h2Client, origin+"/healthz")
	h3CtrlOK := probeEndpoint("Control Plane HTTP/3 BBRv3 (/healthz)", h3Client, origin+"/healthz")
	dummyBlob := dataOrigin + "/blobs/" + strings.Repeat("0", 64)
	probeEndpoint("Dataplane HTTP/2 TCP (/blobs/...)", h2Client, dummyBlob)
	h3DataOK := probeEndpoint("Dataplane HTTP/3 BBRv3 (/blobs/...)", h3Client, dummyBlob)
	h3OK := h3CtrlOK || h3DataOK
	fmt.Println()

	if *token != "" {
		apiClient := h2Client
		if h3CtrlOK {
			apiClient = h3Client // single HTTP/3 connection for API + blobs!
		}
		runLibraryBench(origin, *token, apiClient, h2Client, h3Client, h3OK)
	} else {
		fmt.Println("Tip: pass -token <FLDSMDFR_API_TOKEN> to benchmark real thumbnails, photos, and video streaming/scrubbing (read-only).")
	}

	if *secret != "" {
		runSyntheticBench(dataOrigin, strings.TrimRight(*internalURL, "/"), *secret, *uploadMB, h2Client, h3Client, h3OK)
	} else {
		fmt.Println("Tip: pass -secret <MEATBLOB_SECRET> to benchmark synthetic single-shot & chunked upload + download throughput.")
	}
	fmt.Println()
	telemetry.PrintSummary()
}

func newH2Client() *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			TLSClientConfig:     &tls.Config{MinVersion: tls.VersionTLS13},
			ForceAttemptHTTP2:   true,
			MaxIdleConns:        64,
			MaxIdleConnsPerHost: 64,
			IdleConnTimeout:     90 * time.Second,
			HTTP2: &http.HTTP2Config{
				MaxReadFrameSize:              1 << 20,
				MaxReceiveBufferPerStream:     2 << 20,
				MaxReceiveBufferPerConnection: 3 << 20,
			},
		},
		Timeout: 5 * time.Minute,
	}
}

func newH3Client(telemetry *quicTelemetry) (*http.Client, func()) {
	qCfg := meatblob.QUICConfig(true, true)
	qCfg.Tracer = func(_ context.Context, _ bool, _ quic.ConnectionID) qlogwriter.Trace {
		telemetry.mu.Lock()
		telemetry.conns++
		telemetry.mu.Unlock()
		return telemetry
	}
	tr := &http3.Transport{
		TLSClientConfig: &tls.Config{
			MinVersion:         tls.VersionTLS13,
			ClientSessionCache: tls.NewLRUClientSessionCache(16),
		},
		QUICConfig: qCfg,
	}
	return &http.Client{Transport: tr, Timeout: 5 * time.Minute}, func() { _ = tr.Close() }
}

func probeEndpoint(label string, client *http.Client, url string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	t0 := time.Now()
	resp, err := client.Do(req)
	if err != nil {
		fmt.Printf("  %-38s unavailable (%v)\n", label, err)
		return false
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	cold := time.Since(t0)

	var warm []time.Duration
	for range 5 {
		ts := time.Now()
		r2, err := client.Get(url)
		if err != nil {
			fmt.Printf("  %-38s warm failed: %v\n", label, err)
			return false
		}
		_, _ = io.Copy(io.Discard, r2.Body)
		r2.Body.Close()
		warm = append(warm, time.Since(ts))
	}
	slices.Sort(warm)
	fmt.Printf("  %-38s proto=%-8s status=%d  cold=%6.1f ms  warm_p50=%5.1f ms\n",
		label, resp.Proto, resp.StatusCode, ms(cold), ms(warm[len(warm)/2]))
	return true
}

func runLibraryBench(baseURL, token string, apiClient, h2Client, h3Client *http.Client, h3OK bool) {
	fmt.Println("--- Read-Only Live Library Benchmark ---")
	req, _ := http.NewRequest(http.MethodGet, baseURL+"/v1/items?app=barely&limit=500", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := apiClient.Do(req)
	if err != nil {
		log.Fatalf("list items: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		log.Fatalf("list items HTTP %d: %s", resp.StatusCode, string(body))
	}
	var page itemsPage
	if err := json.NewDecoder(resp.Body).Decode(&page); err != nil {
		log.Fatalf("decode items: %v", err)
	}

	var thumbSHAs, photoSHAs, downsampledSHAs []string
	var bestVideo itemRec
	for _, it := range page.Items {
		if it.ThumbSHA256 != "" && len(thumbSHAs) < 60 {
			thumbSHAs = append(thumbSHAs, it.ThumbSHA256)
		}
		if it.Kind == "photo" && it.BlobSHA256 != "" && len(photoSHAs) < 16 {
			photoSHAs = append(photoSHAs, it.BlobSHA256)
		}
		if it.Kind == "photo" && it.DownsampledSHA256 != "" && len(downsampledSHAs) < 16 {
			downsampledSHAs = append(downsampledSHAs, it.DownsampledSHA256)
		}
		if it.Kind == "video" && it.BlobSHA256 != "" && it.SizeBytes > bestVideo.SizeBytes {
			bestVideo = it
		}
	}

	allSHAs := make([]string, 0, len(thumbSHAs)+len(photoSHAs)+len(downsampledSHAs)+1)
	allSHAs = append(allSHAs, thumbSHAs...)
	allSHAs = append(allSHAs, photoSHAs...)
	allSHAs = append(allSHAs, downsampledSHAs...)
	if bestVideo.BlobSHA256 != "" {
		allSHAs = append(allSHAs, bestVideo.BlobSHA256)
	}

	orders := fetchOrders(baseURL, token, apiClient, allSHAs)

	var mbThumbs, mbPhotos, mbDownsampled []string
	for _, s := range thumbSHAs {
		if o, ok := orders[s]; ok && o.Provider == "meatblob" {
			mbThumbs = append(mbThumbs, o.DownloadURL)
		}
	}
	for _, s := range photoSHAs {
		if o, ok := orders[s]; ok && o.Provider == "meatblob" {
			mbPhotos = append(mbPhotos, o.DownloadURL)
		}
	}
	for _, s := range downsampledSHAs {
		if o, ok := orders[s]; ok && o.Provider == "meatblob" {
			mbDownsampled = append(mbDownsampled, o.DownloadURL)
		}
	}
	fmt.Printf("  Found meatblob-hydrated samples: %d thumbs, %d downsampled photos, %d full-res photos, largest video=%.2f MB\n\n",
		len(mbThumbs), len(mbDownsampled), len(mbPhotos), float64(bestVideo.SizeBytes)/1e6)

	if len(mbThumbs) > 0 {
		if h3OK {
			benchParallelDownloads("Thumbs (pass 1 - H3 warm)", "HTTP/3 BBRv3", h3Client, mbThumbs, 12)
			benchParallelDownloads("Thumbs (pass 2 - RAM cache)", "HTTP/3 BBRv3", h3Client, mbThumbs, 12)
		}
		benchParallelDownloads("Thumbs (RAM cache)", "HTTP/2 BBR", h2Client, mbThumbs, 12)
		fmt.Println()
	}

	if len(mbDownsampled) > 0 {
		if h3OK {
			benchParallelDownloads("Viewer tier (x4 cold)", "HTTP/3 BBRv3", h3Client, mbDownsampled, 4)
			benchParallelDownloads("Viewer tier (x1 warm)", "HTTP/3 BBRv3", h3Client, mbDownsampled, 1)
			benchParallelDownloads("Viewer tier (x4 warm)", "HTTP/3 BBRv3", h3Client, mbDownsampled, 4)
		}
		benchParallelDownloads("Viewer tier (x4 warm)", "HTTP/2 BBR", h2Client, mbDownsampled, 4)
		fmt.Println()
	}

	if len(mbPhotos) > 0 {
		if h3OK {
			benchParallelDownloads("Full-Res Photos (cold XFS)", "HTTP/3 BBRv3", h3Client, mbPhotos, 4)
			benchParallelDownloads("Full-Res Photos (warm RAM)", "HTTP/3 BBRv3", h3Client, mbPhotos, 4)
		}
		benchParallelDownloads("Full-Res Photos (warm RAM)", "HTTP/2 BBR", h2Client, mbPhotos, 4)
		fmt.Println()
	}

	if o, ok := orders[bestVideo.BlobSHA256]; ok && o.Provider == "meatblob" {
		if h3OK {
			benchStreamDownload("Largest Video Stream", "HTTP/3 BBRv3", h3Client, o.DownloadURL)
		}
		benchStreamDownload("Largest Video Stream", "HTTP/2 BBR", h2Client, o.DownloadURL)
		if h3OK {
			benchRangeSeeks("Video 1MB Scrub Seeks (x10)", "HTTP/3 BBRv3", h3Client, o.DownloadURL, bestVideo.SizeBytes)
		}
		benchRangeSeeks("Video 1MB Scrub Seeks (x10)", "HTTP/2 BBR", h2Client, o.DownloadURL, bestVideo.SizeBytes)
		fmt.Println()
	} else if bestVideo.BlobSHA256 != "" {
		fmt.Printf("  Largest video (%s, %.2f MB) not yet hydrated to meatblob (provider=%s).\n\n",
			bestVideo.Name, float64(bestVideo.SizeBytes)/1e6, orders[bestVideo.BlobSHA256].Provider)
	}
}

func fetchOrders(baseURL, token string, client *http.Client, shas []string) map[string]struct {
	Provider    string            `json:"provider"`
	DownloadURL string            `json:"download_url"`
	Headers     map[string]string `json:"headers"`
} {
	body, _ := json.Marshal(map[string]any{"sha256s": shas})
	req, _ := http.NewRequest(http.MethodPost, baseURL+"/v1/orderup/batch", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		log.Fatalf("orderup batch: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(resp.Body)
		log.Fatalf("orderup batch HTTP %d: %s", resp.StatusCode, string(b))
	}
	var out orderResp
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		log.Fatalf("decode orderup: %v", err)
	}
	return out.Orders
}

func benchParallelDownloads(label, proto string, client *http.Client, urls []string, conc int) {
	sem := make(chan struct{}, conc)
	var (
		wg         sync.WaitGroup
		mu         sync.Mutex
		totalBytes int64
		lats       []time.Duration
		errs       int
	)
	start := time.Now()
	for _, u := range urls {
		wg.Add(1)
		go func(url string) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			t0 := time.Now()
			resp, err := client.Get(url)
			if err != nil {
				mu.Lock()
				errs++
				mu.Unlock()
				return
			}
			n, err := io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			d := time.Since(t0)
			mu.Lock()
			if err != nil || resp.StatusCode != http.StatusOK {
				errs++
			} else {
				totalBytes += n
				lats = append(lats, d)
			}
			mu.Unlock()
		}(u)
	}
	wg.Wait()
	wall := time.Since(start)
	if len(lats) == 0 {
		fmt.Printf("  %-28s [%-12s] FAILED (errs=%d)\n", label, proto, errs)
		return
	}
	slices.Sort(lats)
	mbs := float64(totalBytes) / wall.Seconds() / 1e6
	fmt.Printf("  %-28s [%-12s] %3d ok (%d err)  %6.2f MB in %5.2fs -> %6.2f MB/s (%6.1f Mbps) | p50=%5.1f ms p95=%5.1f ms\n",
		label, proto, len(lats), errs, float64(totalBytes)/1e6, wall.Seconds(), mbs, mbs*8,
		ms(lats[len(lats)/2]), ms(lats[(len(lats)*95)/100]))
}

func benchStreamDownload(label, proto string, client *http.Client, url string) {
	t0 := time.Now()
	resp, err := client.Get(url)
	if err != nil {
		fmt.Printf("  %-28s [%-12s] FAILED: %v\n", label, proto, err)
		return
	}
	ttfb := time.Since(t0)
	n, err := io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	total := time.Since(t0)
	if err != nil || resp.StatusCode != http.StatusOK {
		fmt.Printf("  %-28s [%-12s] HTTP %d err=%v\n", label, proto, resp.StatusCode, err)
		return
	}
	mbs := float64(n) / total.Seconds() / 1e6
	fmt.Printf("  %-28s [%-12s] %6.2f MB in %5.2fs -> %6.2f MB/s (%6.1f Mbps) | TTFB=%5.1f ms (%s)\n",
		label, proto, float64(n)/1e6, total.Seconds(), mbs, mbs*8, ms(ttfb), resp.Proto)
}

func benchRangeSeeks(label, proto string, client *http.Client, url string, size int64) {
	const chunk int64 = 1 << 20
	if size <= chunk {
		return
	}
	var ttfbs, totals []time.Duration
	var totalBytes int64
	for i := range 10 {
		off := (size - chunk) * int64(i) / 9
		req, _ := http.NewRequest(http.MethodGet, url, nil)
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", off, off+chunk-1))
		t0 := time.Now()
		resp, err := client.Do(req)
		if err != nil {
			fmt.Printf("  %-28s [%-12s] seek %d failed: %v\n", label, proto, i, err)
			return
		}
		ttfb := time.Since(t0)
		n, err := io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != http.StatusPartialContent {
			fmt.Printf("  %-28s [%-12s] seek %d HTTP %d err=%v\n", label, proto, i, resp.StatusCode, err)
			return
		}
		totalBytes += n
		ttfbs = append(ttfbs, ttfb)
		totals = append(totals, time.Since(t0))
	}
	slices.Sort(ttfbs)
	slices.Sort(totals)
	var sumTotal time.Duration
	for _, d := range totals {
		sumTotal += d
	}
	mbs := float64(totalBytes) / sumTotal.Seconds() / 1e6
	fmt.Printf("  %-28s [%-12s] 10x1MB -> %6.2f MB/s (%6.1f Mbps) | TTFB p50=%5.1f ms p95=%5.1f ms | full_1MB p50=%5.1f ms\n",
		label, proto, mbs, mbs*8, ms(ttfbs[len(ttfbs)/2]), ms(ttfbs[(len(ttfbs)*95)/100]), ms(totals[len(totals)/2]))
}

func putSingleBlob(client *http.Client, url string, buf []byte, contentType string) error {
	req, _ := http.NewRequest(http.MethodPut, url, bytes.NewReader(buf))
	req.ContentLength = int64(len(buf))
	req.Header.Set("Content-Type", contentType)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

func makeRandomBlob(sizeBytes int) ([]byte, string) {
	buf := make([]byte, sizeBytes)
	if _, err := rand.Read(buf); err != nil {
		log.Fatalf("rand: %v", err)
	}
	sum := sha256.Sum256(buf)
	return buf, hex.EncodeToString(sum[:])
}

// runUploadSuite benchmarks single-shot PUT, 4-stream parallel PUT, and 8MB-chunked video PUT
// using fresh unique SHAs per transport so CAS deduplication never skips a real write.
func runUploadSuite(proto string, client *http.Client, blobURL, secret string, sizeMB int, exp time.Time) (createdSHAs []string, downloadURL string) {
	// 1) Single-shot 4 MB photo PUT
	photoBuf, photoSHA := makeRandomBlob(4 << 20)
	photoPutURL := meatblob.SignBlobURL(blobURL, secret, meatblob.OpPut, photoSHA, int64(len(photoBuf)), exp)
	tp := time.Now()
	if err := putSingleBlob(client, photoPutURL, photoBuf, "image/heic"); err != nil {
		fmt.Printf("  %-28s [%-12s] FAILED: %v\n", "Single-Shot Photo PUT (4MB)", proto, err)
	} else {
		d := time.Since(tp)
		mbs := float64(len(photoBuf)) / d.Seconds() / 1e6
		fmt.Printf("  %-28s [%-12s] %6.2f MB in %5.2fs -> %6.2f MB/s (%6.1f Mbps)\n",
			"Single-Shot Photo PUT (4MB)", proto, float64(len(photoBuf))/1e6, d.Seconds(), mbs, mbs*8)
		createdSHAs = append(createdSHAs, photoSHA)
	}

	// 2) Parallel 4x4 MB photo burst (tests multi-stream upload multiplexing on one connection)
	type pItem struct {
		buf []byte
		sha string
		url string
	}
	burst := make([]pItem, 4)
	for i := range burst {
		b, s := makeRandomBlob(4 << 20)
		burst[i] = pItem{
			buf: b,
			sha: s,
			url: meatblob.SignBlobURL(blobURL, secret, meatblob.OpPut, s, int64(len(b)), exp),
		}
	}
	var (
		wg       sync.WaitGroup
		mu       sync.Mutex
		burstErr error
		totBurst int64
	)
	tb := time.Now()
	for _, it := range burst {
		wg.Add(1)
		go func(item pItem) {
			defer wg.Done()
			if err := putSingleBlob(client, item.url, item.buf, "image/heic"); err != nil {
				mu.Lock()
				if burstErr == nil {
					burstErr = err
				}
				mu.Unlock()
				return
			}
			mu.Lock()
			totBurst += int64(len(item.buf))
			createdSHAs = append(createdSHAs, item.sha)
			mu.Unlock()
		}(it)
	}
	wg.Wait()
	if burstErr != nil {
		fmt.Printf("  %-28s [%-12s] FAILED: %v\n", "Parallel 4x4MB Photo PUT", proto, burstErr)
	} else {
		d := time.Since(tb)
		mbs := float64(totBurst) / d.Seconds() / 1e6
		fmt.Printf("  %-28s [%-12s] %6.2f MB in %5.2fs -> %6.2f MB/s (%6.1f Mbps)\n",
			"Parallel 4x4MB Photo PUT", proto, float64(totBurst)/1e6, d.Seconds(), mbs, mbs*8)
	}

	// 3) Chunked resumable video PUT (8 MB chunks)
	vidBuf, vidSHA := makeRandomBlob(sizeMB << 20)
	putURL := meatblob.SignBlobURL(blobURL, secret, meatblob.OpPut, vidSHA, int64(len(vidBuf)), exp)
	const chunkSize = 8 << 20
	tv := time.Now()
	var chunkFailed error
	for off := 0; off < len(vidBuf); off += chunkSize {
		end := min(off+chunkSize, len(vidBuf))
		req, _ := http.NewRequest(http.MethodPut, putURL, bytes.NewReader(vidBuf[off:end]))
		req.ContentLength = int64(end - off)
		req.Header.Set("Content-Type", "application/octet-stream")
		req.Header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", off, end-1, len(vidBuf)))
		resp, err := client.Do(req)
		if err != nil {
			chunkFailed = err
			break
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		expected := http.StatusPermanentRedirect
		if end == len(vidBuf) {
			expected = http.StatusOK
		}
		if resp.StatusCode != expected {
			chunkFailed = fmt.Errorf("chunk at %d HTTP %d (want %d): %s", off, resp.StatusCode, expected, strings.TrimSpace(string(body)))
			break
		}
	}
	if chunkFailed != nil {
		fmt.Printf("  %-28s [%-12s] FAILED: %v\n", "Chunked Video PUT (8MB)", proto, chunkFailed)
	} else {
		d := time.Since(tv)
		mbs := float64(len(vidBuf)) / d.Seconds() / 1e6
		fmt.Printf("  %-28s [%-12s] %6.2f MB in %5.2fs -> %6.2f MB/s (%6.1f Mbps)\n",
			"Chunked Video PUT (8MB)", proto, float64(len(vidBuf))/1e6, d.Seconds(), mbs, mbs*8)
		createdSHAs = append(createdSHAs, vidSHA)
		downloadURL = meatblob.SignBlobURL(blobURL, secret, meatblob.OpGet, vidSHA, -1, exp)
	}
	return createdSHAs, downloadURL
}

func runSyntheticBench(blobURL, internalURL, secret string, sizeMB int, h2Client, h3Client *http.Client, h3OK bool) {
	fmt.Printf("--- Synthetic Upload + Download Head-to-Head (%d MB video + 4 MB photos) ---\n", sizeMB)
	exp := time.Now().Add(15 * time.Minute)
	var cleanupSHAs []string
	var getURL string

	if h3OK {
		shasH3, gH3 := runUploadSuite("HTTP/3 BBRv3", h3Client, blobURL, secret, sizeMB, exp)
		cleanupSHAs = append(cleanupSHAs, shasH3...)
		getURL = gH3
		fmt.Println()
	}

	shasH2, gH2 := runUploadSuite("HTTP/2 BBR", h2Client, blobURL, secret, sizeMB, exp)
	cleanupSHAs = append(cleanupSHAs, shasH2...)
	if getURL == "" {
		getURL = gH2
	}
	fmt.Println()

	if getURL != "" {
		if h3OK {
			benchStreamDownload("Synthetic Download", "HTTP/3 BBRv3", h3Client, getURL)
		}
		benchStreamDownload("Synthetic Download", "HTTP/2 BBR", h2Client, getURL)
		if h3OK {
			benchRangeSeeks("Synthetic 1MB Seeks (x10)", "HTTP/3 BBRv3", h3Client, getURL, int64(sizeMB<<20))
		}
		benchRangeSeeks("Synthetic 1MB Seeks (x10)", "HTTP/2 BBR", h2Client, getURL, int64(sizeMB<<20))
		fmt.Println()
	}

	if internalURL != "" && len(cleanupSHAs) > 0 {
		for _, s := range cleanupSHAs {
			req, _ := http.NewRequestWithContext(context.Background(), http.MethodDelete, internalURL+"/internal/blobs/"+s, nil)
			req.Header.Set("X-Meatblob-Secret", secret)
			resp, err := h2Client.Do(req)
			if err != nil {
				fmt.Printf("  cleanup %s error: %v\n", s[:12], err)
			} else {
				resp.Body.Close()
			}
		}
		fmt.Printf("  Cleaned up %d synthetic blob(s) via %s\n", len(cleanupSHAs), internalURL)
	} else if len(cleanupSHAs) > 0 {
		fmt.Printf("  Cleanup synthetic blobs on server:\n  ssh -i <ssh-key> <user>@<server-ip> 'SEC=$(sudo awk -F= \"/^MEATBLOB_SECRET=/{print \\$2}\" /etc/fldsmdfr/env); for s in %s; do curl -s -X DELETE -H \"X-Meatblob-Secret: $SEC\" http://127.0.0.1:8081/internal/blobs/$s; done; echo Cleaned'\n",
			strings.Join(cleanupSHAs, " "))
	}
}

func ms(d time.Duration) float64 {
	return float64(d.Microseconds()) / 1000.0
}
