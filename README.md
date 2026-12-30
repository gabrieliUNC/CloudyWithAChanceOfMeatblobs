## Cloudy with a Chance of Meatblobs

My phone has ~53GB storage, ~43GB if you dont want to deal with apple's systemdata. This has made it a bit of an endeavor to use without constantly taking storage into consideration for each new app/media download or video.

The main contribution to my remaining space is photos/videos (~20GB) so I figured it would be worthwhile to store these remotely while keeping them accessible on my phone. both apple and google photos only provide 5GB free storage :(

So here we are. time to chef up our own, completely free, remote blob storage impl.

### Ingredients:
- Oracle DevBox (2 ocpus, 10GB ram)
- your very own domain (okay, i guess this isnt really free but I already had one)
- llm of choice :p

#### Cake (what do we get out of this monstrosity?)
Ideally what I want is off-device storage that doesn't feel like it is off-device. Here are some metrics that are hopefully convincing. Especially since we don't need a remote media app to be *that* responsive.
- seamless scroll / swipes with cached data.
- 1 RTT TTFB GETs and 2 RTT TTFB PUTs.
  - By tuning the quic server congestion and flow control a bit, we can achieve ~2 RTT GETs for our 1800 px(400kB) downsamples while not overloading our client prefetching.
      - ps I spent a lot of time messing around with initcwd and pacinggain here but its a bit challenging to bump these too much without overloading the phone buffers, especially with the prefetching I want.
- Video streaming with 1 RTT TTFB and throughput limited by network bandwidth.

QUIC Tuning Benchmark
```
=== blobbench (curl_cffi) -> https://your-server.example.com ===
  HTTP/3   H3   code=200 handshake=270.2ms cold=358.1ms warm_p50= 82.5ms
  Thumbnails           [HTTP/3] 24 ok (0 err)   0.53 MB in  0.59s ->   0.90 MB/s (   7.2 Mbps) | ttfb_p50= 85.9ms p50=387.4ms p95=490.0ms
  **Viewer 1800px**    [HTTP/3] 12 ok (0 err)   9.01 MB in  0.62s ->  14.43 MB/s ( 115.5 Mbps) | ttfb_p50= 83.0ms p50=157.2ms p95=318.0ms
  Full Photos          [HTTP/3]  8 ok (0 err)  26.51 MB in  1.30s ->  20.32 MB/s ( 162.5 Mbps) | ttfb_p50=101.1ms p50=583.6ms p95=790.8ms
  Video Stream         [HTTP/3]  1 ok (0 err)  16.91 MB in  0.79s ->  21.42 MB/s ( 171.3 Mbps) | ttfb_p50= 81.4ms p50=788.7ms p95=788.7ms
  Video Range Seeks    [HTTP/3] 10 ok (0 err)  10.49 MB in  1.25s ->   8.41 MB/s (  67.3 Mbps) | ttfb_p50= 81.9ms p50=124.1ms p95=127.8ms
  Thumb PUT            [HTTP/3] 12 ok (0 err)   0.47 MB in  0.63s ->   0.74 MB/s (   5.9 Mbps) | p50=135.9ms p95=371.0ms
  Viewer PUT           [HTTP/3]  4 ok (0 err)   4.28 MB in  2.61s ->   1.64 MB/s (  13.1 Mbps) | p50=1449.6ms p95=1467.3ms
  Full Photo PUT       [HTTP/3]  4 ok (0 err)  23.77 MB in  8.71s ->   2.73 MB/s (  21.8 Mbps) | p50=8615.2ms p95=8705.8ms
  Video PUT            [HTTP/3]  1 ok (0 err)   8.07 MB in  4.97s ->   1.62 MB/s (  13.0 Mbps) | p50=4973.1ms p95=4973.1ms
```


Okay, ikik, for reads essentially everything but 1800px looks a bit rough. Thats why I put the asterisks next to the 1800px GET :). Fortunately, this is good enough though with a few client side changes.
- Just cache thumbnails on device to get 0 network latency on zoomed-out display. These are tiny. With my 4k photos, they use <120MB.
- Prefetching!!! On user photo click, load the photo. Then, load the row after and before. This gets us to nearly 0 network latency on linear scrolling.
- Most photo apps (eg Apple photos) already display photos at lower resolution. Lets do this and we can just put the og photo in cold storage async and forget about Full size photos.

QUIC Tuning Benchmark Reads with fast client
```
=== blobbench (curl_cffi) -> https://your-server.example.com ===
  Thumbnails           0ms
  Viewer 1800px        [HTTP/3] 12 ok (0 err)   9.01 MB in  0.62s ->  14.43 MB/s ( 115.5 Mbps) | ttfb_p50= 83.0ms p50=157.2ms p95=318.0ms
  Full Photos          who cares
  Video Stream         [HTTP/3]  1 ok (0 err)  16.91 MB in  0.79s ->  21.42 MB/s ( 171.3 Mbps) | ttfb_p50= 81.4ms p50=788.7ms p95=788.7ms
  Video Range Seeks    [HTTP/3] 10 ok (0 err)  10.49 MB in  1.25s ->   8.41 MB/s (  67.3 Mbps) | ttfb_p50= 81.9ms p50=124.1ms p95=127.8ms
```
much better.
