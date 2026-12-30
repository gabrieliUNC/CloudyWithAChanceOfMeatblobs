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
  - By tuning the quic server congestion and flow control a bit, we can achieve ~2-3 RTT GETs for our 1800 px(400kB) downsamples while not overloading our client prefetching.
      - ps I spent a lot of time messing around with initcwd and pacinggain here but its a bit challenging to bump these too much without overloading the phone buffers, especially with the prefetching I want.
- Video streaming with 1 RTT TTFB and throughput limited by network bandwidth.

QUIC Tuning Benchmark
```
=== blobbench (curl_cffi) -> https://your.domain.com ===
  HTTP/3   H3   code=200 handshake= 70.5ms cold= 89.9ms warm_p50= 18.7ms
  Thumbnails           [HTTP/3] 24 ok (0 err)   0.53 MB in  0.13s ->   4.24 MB/s (  33.9 Mbps) | ttfb_p50= 20.9ms p50= 57.3ms p95= 97.3ms
  **Viewer 1800px**    [HTTP/3] 12 ok (0 err)   9.01 MB in  0.20s ->  44.38 MB/s ( 355.0 Mbps) | ttfb_p50= 20.4ms p50= 58.5ms p95= 93.6ms
  Full Photos          [HTTP/3]  8 ok (0 err)  26.51 MB in  0.36s ->  74.17 MB/s ( 593.3 Mbps) | ttfb_p50= 23.0ms p50=165.9ms p95=204.3ms
  Video Stream         [HTTP/3]  1 ok (0 err)  16.91 MB in  0.27s ->  62.96 MB/s ( 503.6 Mbps) | ttfb_p50= 19.8ms p50=267.4ms p95=267.4ms
  Video Range Seeks    [HTTP/3] 10 ok (0 err)  10.49 MB in  0.39s ->  27.00 MB/s ( 216.0 Mbps) | ttfb_p50= 19.8ms p50= 33.1ms p95= 55.5ms
```


Okay, ikik, for photos, essentially everything but 1800px looks a bit rough. Thats why I put the asterisks next to the 1800px GET :). Fortunately, this is good enough though with a few client side changes.
- Just cache thumbnails on device to get 0 network latency on zoomed-out display. These are tiny. With my 4k photos, they use <120MB.
- Prefetching!!! On user photo click, load the photo. Then, load the row after and before. This gets us to 0 network latency on linear scrolling.
- Most photo apps (eg Apple photos) already display photos at lower resolution. Lets do this and we can just put the og photo in cold storage async and forget about Full size photos.

QUIC Tuning Benchmark Reads with fast client
```
=== blobbench (curl_cffi) -> https://your-server.example.com ===
  Thumbnails           0ms
  **Viewer 1800px**    [HTTP/3] 12 ok (0 err)   9.01 MB in  0.20s ->  44.38 MB/s ( 355.0 Mbps) | ttfb_p50= 20.4ms p50= 58.5ms p95= 93.6ms
  Full Photos          who cares
  Video Stream         [HTTP/3]  1 ok (0 err)  16.91 MB in  0.27s ->  62.96 MB/s ( 503.6 Mbps) | ttfb_p50= 19.8ms p50=267.4ms p95=267.4ms
  Video Range Seeks    [HTTP/3] 10 ok (0 err)  10.49 MB in  0.39s ->  27.00 MB/s ( 216.0 Mbps) | ttfb_p50= 19.8ms p50= 33.1ms p95= 55.5ms
```
much better.


Potentially More Stuff
- connection pooling
- push reads to edge on cloudflare
- use standard swift libs for caching / prefetching
- better batching of requests
- priority processing
- distribute across multiple hosts
