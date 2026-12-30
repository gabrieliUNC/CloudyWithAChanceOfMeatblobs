import Foundation
import ImageIO
import UIKit

private final class ImageMemoryCache: @unchecked Sendable {
    private let cache = NSCache<NSString, UIImage>()

    init(countLimit: Int, totalCostLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: UIImage, forKey key: String, cost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Bounded, priority-ordered (visible LIFO before prefetch LIFO) concurrency limiter for thumbnail disk+ImageIO decodes.
/// Prevents 16-column flick scrolling from spawning hundreds of competing Task.detached threads.
private final class ThumbDecodeGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let cont: CheckedContinuation<Bool, Never>
    }

    private let maxConcurrent: Int
    private let lock = NSLock()
    private var active = 0
    private var highWaiters: [Waiter] = []
    private var lowWaiters: [Waiter] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    func withPermit<T: Sendable>(highPriority: Bool, _ work: @escaping @Sendable () -> T?) async -> T? {
        guard await acquire(highPriority: highPriority) else { return nil }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return await runCancellableOffActor(priority: highPriority ? .userInitiated : .utility, work)
    }

    private func acquire(highPriority: Bool) async -> Bool {
        if Task.isCancelled { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let decision: Bool? = lock.withLock {
                    if Task.isCancelled { return false }
                    if active < maxConcurrent {
                        active += 1
                        return true
                    }
                    let waiter = Waiter(id: id, cont: cont)
                    if highPriority {
                        highWaiters.append(waiter)
                    } else {
                        lowWaiters.append(waiter)
                    }
                    return nil
                }
                if let decision {
                    cont.resume(returning: decision)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                if let idx = self.highWaiters.firstIndex(where: { $0.id == id }) {
                    return self.highWaiters.remove(at: idx).cont
                }
                if let idx = self.lowWaiters.firstIndex(where: { $0.id == id }) {
                    return self.lowWaiters.remove(at: idx).cont
                }
                return nil
            }
            cancelled?.resume(returning: false)
        }
    }

    private func release() {
        let next: CheckedContinuation<Bool, Never>? = lock.withLock {
            if let waiter = highWaiters.popLast() {
                return waiter.cont
            }
            if let waiter = lowWaiters.popLast() {
                return waiter.cont
            }
            active = max(0, active - 1)
            return nil
        }
        next?.resume(returning: true)
    }
}

/// Runs blocking disk/ImageIO work off-actor while strictly propagating parent Swift Task cancellation.
private func runCancellableOffActor<T: Sendable>(
    priority: TaskPriority,
    _ work: @escaping @Sendable () -> T
) async -> T {
    let inner = Task.detached(priority: priority) {
        work()
    }
    return await withTaskCancellationHandler {
        await inner.value
    } onCancel: {
        inner.cancel()
    }
}

/// Three-tier on-device CAS cache (split RAM + Caches/BarelyBlobs/{thumbs,originals,videos}):
/// - Thumbnails: uncapped on disk (~20 KB each -> ~200 MB per 10,000 items, excluded from iCloud Backup).
/// - Originals: 1 GB access-time LRU bucket (~400–500 full-res photos, 150 MB single-file guard).
/// - Videos: 1 GB access-time LRU bucket (350 MB single-file guard, zero-RAM streaming downloads).
actor BlobCache {
    static let shared = BlobCache()

    static let maxOriginalBytes: Int64 = 1_000_000_000           // 1.0 GB LRU cap for full-res photos
    static let maxSingleOriginalBytes: Int64 = 150_000_000       // 150 MB single-photo guard
    static let maxVideoBytes: Int64 = 1_000_000_000              // 1.0 GB LRU cap for cached videos
    static let maxSingleVideoBytes: Int64 = 350_000_000          // 350 MB single-video guard
    static let backgroundCacheVideoLimit: Int64 = 250_000_000    // deferred background cache ceiling for watched videos
    static let directLocalVideoLimit: Int64 = 3_000_000          // <= 3 MB tiny clips download once directly; larger clips start streaming immediately
    static let prefetchSmallVideoLimit: Int64 = 40_000_000       // pre-download ±1 clips up to 40 MB
    static let recentWriteThroughWindow: TimeInterval = 90 * 24 * 3600 // 90 days
    private static let legacyCleanedKey = "barely_blobcache_legacy_cleaned_v1"

    enum VideoPlaybackSource: Sendable {
        case localFile(URL)
        case remoteStream(DownloadOrder)
    }

    struct CacheStats: Sendable {
        let thumbsBytes: Int64
        let originalsBytes: Int64
        let videosBytes: Int64
        var totalBytes: Int64 { thumbsBytes + originalsBytes + videosBytes }
    }

    enum ThumbBucket: String, Sendable {
        case hi = "hi"   // 320px (1 column)
        case md = "md"   // 200px (2–3 columns, ~160 KB decoded)
        case sm = "sm"   // 140px (4–6 columns, ~78 KB decoded — 2.5× more tiles fit in RAM)
        case lo = "lo"   // 88px  (7–16 columns, ~31 KB decoded)

        var maxPixels: Int {
            switch self {
            case .hi: return 320
            case .md: return 200
            case .sm: return 140
            case .lo: return 88
            }
        }

        static func forColumns(_ columns: Int) -> ThumbBucket {
            if columns <= 1 { return .hi }
            if columns <= 3 { return .md }
            if columns <= 6 { return .sm }
            return .lo
        }
    }

    private struct ThumbWaiter {
        let id: UUID
        let cont: CheckedContinuation<Data?, Never>
    }

    private let rootDir: URL
    private nonisolated let thumbDir: URL
    private nonisolated let originalDir: URL
    private nonisolated let videoDir: URL

    // Separate RAM caches so fullscreen originals never evict cached grid thumbnails.
    private nonisolated let thumbMemory = ImageMemoryCache(countLimit: 4000, totalCostLimit: 112 * 1024 * 1024)
    private nonisolated let originalMemory = ImageMemoryCache(countLimit: 8, totalCostLimit: 120 * 1024 * 1024)
    private nonisolated let thumbDecodeGate = ThumbDecodeGate(maxConcurrent: 4)

    // Single continuous 0 ms LIFO thumbnail download pump state
    private var pendingNetworkSHAs: [String] = []
    private var pendingNetworkSet: Set<String> = []
    private var inFlightNetworkSHAs: Set<String> = []
    private var networkWaiters: [String: [ThumbWaiter]] = [:]
    private var networkPumpTask: Task<Void, Never>?
    private var lastPumpClient: FLDSMDFRClient?

    // Full-res photo download + decode coalescing (claim-protected against outer prefetch cancellation)
    private var inFlightData: [String: Task<Data, Error>] = [:]
    private var inFlightImages: [String: Task<(Data, UIImage), Error>] = [:]
    private var activeOriginalClaimCounts: [String: Int] = [:]

    // Video streaming order cache + zero-RAM file download coalescing
    private var cachedVideoOrders: [String: (order: DownloadOrder, fetchedAt: Date)] = [:]
    private var inFlightVideoFiles: [String: Task<URL, Error>] = [:]
    private var claimedVideoDownloads: Set<String> = []

    // Originals & Videos LRU accounting (thumbnails are uncapped and scanned lazily only in stats())
    private var originalsBytes: Int64 = 0
    private var originalsInitialized = false
    private var originalsScanTask: Task<Int64, Never>?
    private var videosBytes: Int64 = 0
    private var videosInitialized = false
    private var videosScanTask: Task<Int64, Never>?
    private var clearGeneration: UInt64 = 0

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.rootDir = caches.appendingPathComponent("BarelyBlobs", isDirectory: true)
        self.thumbDir = rootDir.appendingPathComponent("thumbs", isDirectory: true)
        self.originalDir = rootDir.appendingPathComponent("originals", isDirectory: true)
        self.videoDir = rootDir.appendingPathComponent("videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: originalDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)

        let origMem = self.originalMemory
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            origMem.removeAll()
        }
    }

    /// Synchronous, thread-safe RAM lookup (0.001 ms, zero actor hop) so grid tiles paint on the exact first frame.
    nonisolated func memoryImage(for sha256: String, bucket: ThumbBucket = .md) -> UIImage? {
        if let exact = thumbMemory.image(forKey: "thumb:\(bucket.rawValue):\(sha256)") {
            return exact
        }
        switch bucket {
        case .lo:
            return thumbMemory.image(forKey: "thumb:sm:\(sha256)")
                ?? thumbMemory.image(forKey: "thumb:md:\(sha256)")
                ?? thumbMemory.image(forKey: "thumb:hi:\(sha256)")
        case .sm:
            return thumbMemory.image(forKey: "thumb:md:\(sha256)")
                ?? thumbMemory.image(forKey: "thumb:hi:\(sha256)")
        case .md:
            return thumbMemory.image(forKey: "thumb:hi:\(sha256)")
        case .hi:
            return nil
        }
    }

    /// Best already-decoded thumbnail in RAM for fullscreen viewer/share instant preview.
    nonisolated func bestMemoryImage(for sha256: String) -> UIImage? {
        thumbMemory.image(forKey: "thumb:hi:\(sha256)")
            ?? thumbMemory.image(forKey: "thumb:md:\(sha256)")
            ?? thumbMemory.image(forKey: "thumb:sm:\(sha256)")
            ?? thumbMemory.image(forKey: "thumb:lo:\(sha256)")
    }

    /// Synchronous RAM lookup for a pre-decoded full-res original so ViewerView swipes paint sharp on frame 0.
    nonisolated func memoryOriginalImage(for sha256: String) -> UIImage? {
        originalMemory.image(forKey: "orig:\(sha256)")
    }

    /// Cleans any legacy flat files once and enforces the 1 GB originals + 1 GB videos LRU limits off-actor.
    func enforceLimits() async {
        await ensureOriginalsLoaded()
        await evictOriginalsIfNeeded()
        await ensureVideosLoaded()
        await evictVideosIfNeeded()
    }

    /// Writes a 320px thumbnail (HEIC or JPEG) to the uncapped disk cache (off-actor) and optionally warms RAM.
    @discardableResult
    func store(data: Data, decoded: UIImage? = nil, for sha256: String, cacheInMemory: Bool = true) async -> UIImage? {
        let url = thumbDir.appendingPathComponent(sha256)
        let img: UIImage? = await Task.detached(priority: .utility) {
            Self.writeCASFileIfNeeded(data: data, to: url)
            guard cacheInMemory else { return nil }
            return decoded ?? Self.decodeThumbnail(data: data, maxPixels: ThumbBucket.md.maxPixels)
        }.value
        if let img {
            thumbMemory.set(img, forKey: "thumb:md:\(sha256)", cost: Self.memoryCost(for: img))
        }
        return img
    }

    /// Zero-bandwidth write-through into the 1 GB originals cache for recently captured or manually uploaded photos.
    /// Historical backfill photos (>90 days old) are skipped once the cache has >=500 MB so they never evict recent shots.
    func storeOriginalIfEligible(data: Data, for sha256: String, sortDate: Date?, alwaysCache: Bool = false) async {
        let size = Int64(data.count)
        guard size > 0, size <= Self.maxSingleOriginalBytes else { return }
        await ensureOriginalsLoaded()
        if !alwaysCache {
            let isRecent = sortDate.map { Date().timeIntervalSince($0) <= Self.recentWriteThroughWindow } ?? false
            let hasEarlyHeadroom = originalsBytes < (Self.maxOriginalBytes / 2)
            guard isRecent || hasEarlyHeadroom else { return }
        }
        await writeOriginalToDisk(data, for: sha256)
    }

    /// Fast per-tile thumbnail loader & ahead-of-scroll prefetcher with bounded concurrency + strict cancellation:
    /// 1) Synchronous RAM hit (0 ms)
    /// 2) Bounded LIFO disk decode (~0.5–1.5 ms; highPriority jumps ahead of background prefetch)
    /// 3) Coalesced LIFO network fetch via single active pump (newest visible tiles first)
    @discardableResult
    nonisolated func loadThumbnail(
        sha256: String,
        bucket: ThumbBucket,
        highPriority: Bool = true,
        clientProvider: @escaping @Sendable () -> FLDSMDFRClient
    ) async -> UIImage? {
        if let hit = memoryImage(for: sha256, bucket: bucket) {
            return hit
        }
        guard !Task.isCancelled else { return nil }

        let dir = thumbDir
        let maxPx = bucket.maxPixels
        let mem = thumbMemory
        let key = "thumb:\(bucket.rawValue):\(sha256)"

        let diskImg: UIImage? = await thumbDecodeGate.withPermit(highPriority: highPriority) {
            if let racedHit = mem.image(forKey: key) { return racedHit }
            guard !Task.isCancelled else { return nil }
            let url = dir.appendingPathComponent(sha256)
            guard let data = try? Data(contentsOf: url), !Task.isCancelled else {
                return nil
            }
            return Self.decodeThumbnail(data: data, maxPixels: maxPx)
        }

        if let diskImg {
            thumbMemory.set(diskImg, forKey: key, cost: Self.memoryCost(for: diskImg))
            return diskImg
        }
        guard !Task.isCancelled else { return nil }

        let client = clientProvider()
        guard let data = await requestNetworkThumbnailData(sha256: sha256, client: client, highPriority: highPriority),
              !Task.isCancelled else {
            return nil
        }

        let decoded: UIImage? = await thumbDecodeGate.withPermit(highPriority: highPriority) {
            if let racedHit = mem.image(forKey: key) { return racedHit }
            guard !Task.isCancelled else { return nil }
            return Self.decodeThumbnail(data: data, maxPixels: maxPx)
        }
        if let decoded {
            thumbMemory.set(decoded, forKey: key, cost: Self.memoryCost(for: decoded))
        }
        return decoded
    }

    private nonisolated static func decodeThumbnail(data: Data, maxPixels: Int) -> UIImage? {
        decodeImage(data: data, maxPixels: maxPixels)
    }

    // MARK: - Continuous LIFO Thumbnail Network Pump

    private func requestNetworkThumbnailData(
        sha256: String,
        client: FLDSMDFRClient,
        highPriority: Bool = true
    ) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let waiterID = UUID()
        lastPumpClient = client

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                networkWaiters[sha256, default: []].append(ThumbWaiter(id: waiterID, cont: cont))
                if !inFlightNetworkSHAs.contains(sha256) {
                    if pendingNetworkSet.insert(sha256).inserted {
                        pendingNetworkSHAs.append(sha256)
                    } else if highPriority, let idx = pendingNetworkSHAs.lastIndex(of: sha256), idx < pendingNetworkSHAs.count - 1 {
                        // Promote visible tile ahead of queued off-screen prefetches at the LIFO tail.
                        pendingNetworkSHAs.remove(at: idx)
                        pendingNetworkSHAs.append(sha256)
                    }
                }
                startNetworkPumpIfNeeded()
            }
        } onCancel: {
            Task { await self.cancelThumbWaiter(sha256: sha256, id: waiterID) }
        }
    }

    private func cancelThumbWaiter(sha256: String, id: UUID) {
        guard var list = networkWaiters[sha256] else { return }
        if let idx = list.firstIndex(where: { $0.id == id }) {
            let removed = list.remove(at: idx)
            removed.cont.resume(returning: nil)
        }
        if list.isEmpty {
            networkWaiters.removeValue(forKey: sha256)
            if pendingNetworkSet.remove(sha256) != nil {
                pendingNetworkSHAs.removeAll { $0 == sha256 }
            }
        } else {
            networkWaiters[sha256] = list
        }
    }

    private func startNetworkPumpIfNeeded() {
        guard networkPumpTask == nil, !pendingNetworkSHAs.isEmpty, let client = lastPumpClient else { return }
        let gen = clearGeneration
        networkPumpTask = Task {
            await self.runNetworkPump(initialClient: client, startClearGen: gen)
        }
    }

    private func popNextPendingNetworkSHA() -> String? {
        guard let sha = pendingNetworkSHAs.popLast() else { return nil }
        pendingNetworkSet.remove(sha)
        inFlightNetworkSHAs.insert(sha)
        return sha
    }

    private func runNetworkPump(initialClient: FLDSMDFRClient, startClearGen: UInt64) async {
        defer {
            networkPumpTask = nil
            if !pendingNetworkSHAs.isEmpty && clearGeneration == startClearGen {
                startNetworkPumpIfNeeded()
            }
        }

        let maxConcurrent = 10
        let dir = thumbDir

        while !pendingNetworkSHAs.isEmpty && !Task.isCancelled && clearGeneration == startClearGen {
            var coldSHAs: [String] = []

            await withTaskGroup(of: (String, Data?, Bool).self) { group in
                var inFlight = 0

                func refillSlots() {
                    let client = lastPumpClient ?? initialClient
                    while inFlight < maxConcurrent, !Task.isCancelled, clearGeneration == startClearGen,
                          let sha = popNextPendingNetworkSHA() {
                        inFlight += 1
                        let order = client.directBlobOrder(sha256: sha)
                        group.addTask(priority: .userInitiated) {
                            do {
                                let data = try await client.downloadDirect(order: order)
                                Self.writeCASFileIfNeeded(data: data, to: dir.appendingPathComponent(sha))
                                return (sha, data, false)
                            } catch CloudError.httpError(let code, _) where code == 404 {
                                return (sha, nil, true) // Cold Drive fallback candidate
                            } catch {
                                return (sha, nil, false)
                            }
                        }
                    }
                }

                refillSlots()
                for await (sha, data, isColdMiss) in group {
                    inFlight -= 1
                    if isColdMiss {
                        if networkWaiters[sha] != nil && clearGeneration == startClearGen {
                            coldSHAs.append(sha)
                        } else if clearGeneration == startClearGen {
                            inFlightNetworkSHAs.remove(sha)
                            resumeNetworkWaiters(for: sha, data: nil)
                        }
                    } else if clearGeneration == startClearGen {
                        inFlightNetworkSHAs.remove(sha)
                        resumeNetworkWaiters(for: sha, data: data)
                    }
                    // Keep sliding-window continuously pulling from the LIFO tail unless >=32 live cold misses need flushing.
                    if coldSHAs.count < 32 {
                        refillSlots()
                    }
                }
            }

            if !coldSHAs.isEmpty && clearGeneration == startClearGen {
                let activeCold = coldSHAs.filter { networkWaiters[$0] != nil }
                let staleCold = coldSHAs.filter { networkWaiters[$0] == nil }
                for sha in staleCold {
                    inFlightNetworkSHAs.remove(sha)
                    resumeNetworkWaiters(for: sha, data: nil)
                }
                if !activeCold.isEmpty && !Task.isCancelled && clearGeneration == startClearGen {
                    let client = lastPumpClient ?? initialClient
                    var coldResolved = Set<String>()
                    if let resp = try? await client.orderUpBatch(sha256s: activeCold), clearGeneration == startClearGen {
                        for missingSHA in resp.missing {
                            coldResolved.insert(missingSHA)
                            inFlightNetworkSHAs.remove(missingSHA)
                            resumeNetworkWaiters(for: missingSHA, data: nil)
                        }
                        let entries = Array(resp.orders)
                        await withTaskGroup(of: (String, Data?).self) { group in
                            var nextIdx = 0
                            func enqueueCold() {
                                guard !Task.isCancelled, clearGeneration == startClearGen, nextIdx < entries.count else { return }
                                let (sha, order) = entries[nextIdx]
                                nextIdx += 1
                                group.addTask(priority: .userInitiated) {
                                    guard let data = try? await client.downloadDirect(order: order) else {
                                        return (sha, nil)
                                    }
                                    Self.writeCASFileIfNeeded(data: data, to: dir.appendingPathComponent(sha))
                                    return (sha, data)
                                }
                            }
                            for _ in 0..<min(8, entries.count) { enqueueCold() }
                            for await (sha, data) in group {
                                coldResolved.insert(sha)
                                if clearGeneration == startClearGen {
                                    inFlightNetworkSHAs.remove(sha)
                                    resumeNetworkWaiters(for: sha, data: data)
                                }
                                enqueueCold()
                            }
                        }
                    }
                    if clearGeneration == startClearGen {
                        for sha in activeCold where !coldResolved.contains(sha) {
                            inFlightNetworkSHAs.remove(sha)
                            resumeNetworkWaiters(for: sha, data: nil)
                        }
                    }
                }
            }
        }
    }

    private func resumeNetworkWaiters(for sha: String, data: Data?) {
        guard let waiters = networkWaiters.removeValue(forKey: sha) else { return }
        for w in waiters {
            w.cont.resume(returning: data)
        }
    }

    // MARK: - Originals (1 GB LRU Bucket + Coalesced Decoding + Pipelined Row Batch Prefetch)

    private nonisolated static let viewerDecodeMaxPixels = 2200

    private nonisolated static func decodeOriginal(data: Data, maxPixels: Int = viewerDecodeMaxPixels) -> UIImage? {
        decodeImage(data: data, maxPixels: maxPixels)
    }

    private nonisolated static func decodeImage(data: Data, maxPixels: Int) -> UIImage? {
        autoreleasepool {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let source = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) {
                let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let pw = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
                let ph = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
                let naturalMax = max(pw, ph)
                let effectiveMax = naturalMax > 0 ? min(maxPixels, naturalMax) : maxPixels
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: effectiveMax,
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
                    return UIImage(cgImage: cg)
                }
            }
            guard let raw = UIImage(data: data) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }
    }

    /// Immediately warms an already-disk-cached original into RAM without waiting for any network batch.
    nonisolated func warmOriginalFromDiskIfPresent(sha256: String) async {
        let memKey = "orig:\(sha256)"
        if originalMemory.image(forKey: memKey) != nil { return }
        guard !Task.isCancelled else { return }
        let url = originalDir.appendingPathComponent(sha256)
        let img: UIImage? = await runCancellableOffActor(priority: .utility) {
            guard !Task.isCancelled, let data = try? Data(contentsOf: url) else { return nil }
            Self.touchFile(url)
            return Self.decodeOriginal(data: data)
        }
        if let img {
            originalMemory.set(img, forKey: memKey, cost: Self.memoryCost(for: img))
        }
    }

    /// Returns original blob bytes + pre-decoded UIImage off-actor, coalescing concurrent decode requests.
    func fetchImage(sha256: String, client: FLDSMDFRClient) async throws -> (Data, UIImage) {
        if let active = inFlightImages[sha256] {
            return try await active.value
        }

        let task = Task<(Data, UIImage), Error> {
            let data = try await self.fetchData(sha256: sha256, client: client)
            let memKey = "orig:\(sha256)"
            if let cached = self.originalMemory.image(forKey: memKey) {
                return (data, cached)
            }

            let decoded: UIImage? = await runCancellableOffActor(priority: .userInitiated) {
                Self.decodeOriginal(data: data)
            }

            guard let img = decoded else {
                throw MediaPrep.PrepError.unreadableImage
            }
            self.originalMemory.set(img, forKey: memKey, cost: Self.memoryCost(for: img))
            return (data, img)
        }

        inFlightImages[sha256] = task
        do {
            let result = try await task.value
            if inFlightImages[sha256] == task {
                inFlightImages.removeValue(forKey: sha256)
            }
            return result
        } catch {
            if inFlightImages[sha256] == task {
                inFlightImages.removeValue(forKey: sha256)
            }
            throw error
        }
    }

    private func claimOriginal(_ sha256: String) {
        activeOriginalClaimCounts[sha256, default: 0] += 1
    }

    private func releaseOriginalClaim(_ sha256: String) {
        guard let count = activeOriginalClaimCounts[sha256] else { return }
        if count <= 1 {
            activeOriginalClaimCounts.removeValue(forKey: sha256)
        } else {
            activeOriginalClaimCounts[sha256] = count - 1
        }
    }

    private func cancelUnclaimedOriginalDownload(sha256: String, task: Task<Data, Error>) {
        guard (activeOriginalClaimCounts[sha256] ?? 0) == 0 else { return }
        if inFlightData[sha256] == task {
            task.cancel()
        }
    }

    /// Returns original blob bytes (from 1 GB LRU disk cache if present, coalescing any in-flight download).
    func fetchData(sha256: String, client: FLDSMDFRClient) async throws -> Data {
        let url = originalDir.appendingPathComponent(sha256)
        let diskHit: Data? = await runCancellableOffActor(priority: .userInitiated) {
            guard let existing = try? Data(contentsOf: url) else { return nil }
            Self.touchFile(url)
            return existing
        }
        if let diskHit {
            return diskHit
        }
        if let active = inFlightData[sha256] {
            claimOriginal(sha256)
            defer { releaseOriginalClaim(sha256) }
            do {
                return try await active.value
            } catch where !Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                if inFlightData[sha256] == active {
                    inFlightData.removeValue(forKey: sha256)
                }
            }
        }

        let gen = clearGeneration
        let task = Task<Data, Error> {
            try await Self.downloadBytesWithColdFallback(sha256: sha256, client: client)
        }
        inFlightData[sha256] = task
        claimOriginal(sha256)
        defer { releaseOriginalClaim(sha256) }
        do {
            let data = try await task.value
            if inFlightData[sha256] == task {
                inFlightData.removeValue(forKey: sha256)
            }
            if clearGeneration == gen {
                await writeOriginalToDisk(data, for: sha256)
            }
            return data
        } catch {
            if inFlightData[sha256] == task {
                inFlightData.removeValue(forKey: sha256)
            }
            throw error
        }
    }

    /// Batch-prefetches surrounding originals directly over HTTP/3 (with cold Drive fallback on 404).
    /// Any SHA listed in `decodeToRAM` (e.g. immediate ±1/±2 neighbors) is decoded into `originalMemory`
    /// the instant it arrives or hits disk, never waiting for outer-row downloads to finish first.
    func prefetchOriginalsBatch(
        sha256s: [String],
        decodeToRAM: Set<String> = [],
        client: FLDSMDFRClient
    ) async {
        guard !sha256s.isEmpty, !Task.isCancelled else { return }
        await ensureOriginalsLoaded()

        let dir = originalDir
        var uniqueOrdered: [String] = []
        var seen = Set<String>()
        for sha in sha256s where seen.insert(sha).inserted {
            uniqueOrdered.append(sha)
        }

        // Partition into disk hits (warm immediate ±1/±2 into RAM right away) vs network misses.
        let candidates = uniqueOrdered
        let activeSet = Set(inFlightData.keys)
        let (diskHitsToWarm, misses): ([String], [String]) = await runCancellableOffActor(priority: .utility) {
            var warmHits: [String] = []
            var netMisses: [String] = []
            for sha in candidates {
                let exists = FileManager.default.fileExists(atPath: dir.appendingPathComponent(sha).path)
                if exists {
                    if decodeToRAM.contains(sha) {
                        warmHits.append(sha)
                    }
                } else if !activeSet.contains(sha) {
                    netMisses.append(sha)
                }
            }
            return (warmHits, netMisses)
        }

        // 1) Immediately warm already-cached ±1/±2 neighbors into RAM (~8 ms each, 0 network wait).
        for sha in diskHitsToWarm {
            guard !Task.isCancelled else { return }
            await warmOriginalFromDiskIfPresent(sha256: sha)
        }

        // Also coalesce any already-in-flight ±1/±2 download into RAM as soon as it lands.
        for sha in uniqueOrdered where decodeToRAM.contains(sha) && originalMemory.image(forKey: "orig:\(sha)") == nil {
            if let active = inFlightData[sha] {
                if let data = try? await active.value, !Task.isCancelled {
                    let img: UIImage? = await runCancellableOffActor(priority: .utility) {
                        Self.decodeOriginal(data: data)
                    }
                    if let img {
                        originalMemory.set(img, forKey: "orig:\(sha)", cost: Self.memoryCost(for: img))
                    }
                }
            }
        }

        guard !misses.isEmpty, !Task.isCancelled else { return }

        let gen = clearGeneration
        let pending = misses.filter { inFlightData[$0] == nil }
        guard !pending.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            var nextIdx = 0
            let maxConcurrent = 4

            func enqueueNext() {
                guard !Task.isCancelled, nextIdx < pending.count else { return }
                let sha = pending[nextIdx]
                nextIdx += 1
                let shouldDecode = decodeToRAM.contains(sha)
                group.addTask(priority: shouldDecode ? .userInitiated : .utility) {
                    await self.downloadPrefetchedOriginal(
                        sha256: sha,
                        decodeToRAM: shouldDecode,
                        client: client,
                        startGen: gen
                    )
                }
            }

            for _ in 0..<min(maxConcurrent, pending.count) { enqueueNext() }
            while await group.next() != nil { enqueueNext() }
        }
    }

    private static func downloadBytesWithColdFallback(
        sha256: String,
        client: FLDSMDFRClient
    ) async throws -> Data {
        do {
            return try await client.downloadDirect(order: client.directBlobOrder(sha256: sha256))
        } catch CloudError.httpError(let code, _) where code == 404 {
            let fallback = try await client.orderUp(sha256: sha256)
            return try await client.downloadDirect(order: fallback)
        }
    }

    private func downloadPrefetchedOriginal(
        sha256: String,
        decodeToRAM: Bool,
        client: FLDSMDFRClient,
        startGen: UInt64
    ) async {
        if inFlightData[sha256] != nil { return }
        let task = Task<Data, Error> {
            try await Self.downloadBytesWithColdFallback(sha256: sha256, client: client)
        }
        inFlightData[sha256] = task
        do {
            let data = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.cancelUnclaimedOriginalDownload(sha256: sha256, task: task) }
            }
            if inFlightData[sha256] == task {
                inFlightData.removeValue(forKey: sha256)
            }
            if clearGeneration == startGen {
                // Decode immediate ±1/±2 neighbor straight into RAM before/alongside disk write so swipes paint sharp immediately.
                if decodeToRAM && originalMemory.image(forKey: "orig:\(sha256)") == nil {
                    let img: UIImage? = await runCancellableOffActor(priority: .userInitiated) {
                        Self.decodeOriginal(data: data)
                    }
                    if let img {
                        originalMemory.set(img, forKey: "orig:\(sha256)", cost: Self.memoryCost(for: img))
                    }
                }
                await writeOriginalToDisk(data, for: sha256)
            }
        } catch {
            if inFlightData[sha256] == task {
                inFlightData.removeValue(forKey: sha256)
            }
        }
    }

    /// Fast synchronous disk check for a locally cached full-res photo (zero actor hop for instant Share / Save).
    nonisolated func cachedOriginalFileURL(sha256: String) -> URL? {
        let url = originalDir.appendingPathComponent(sha256)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        Self.touchFile(url)
        return url
    }

    /// Ensures all requested originals are cached on disk and returns their file URLs (zero full-batch RAM spike for Share!).
    /// Fast-paths disk hits with zero directory scan, overlaps in-flight waits with miss fetches, and defers LRU eviction until once at batch end.
    func fetchOriginalFileURLsBatch(
        sha256s: [String],
        client: FLDSMDFRClient
    ) async throws -> [String: URL] {
        let unique = Array(Set(sha256s))
        let dir = originalDir

        var result: [String: URL] = [:]
        var misses: [String] = []
        var activeWaits: [(String, Task<Data, Error>)] = []

        let existingOnDisk: Set<String> = await runCancellableOffActor(priority: .userInitiated) {
            var hits = Set<String>()
            for sha in unique {
                let url = dir.appendingPathComponent(sha)
                if FileManager.default.fileExists(atPath: url.path) {
                    Self.touchFile(url)
                    hits.insert(sha)
                }
            }
            return hits
        }

        for sha in unique {
            if existingOnDisk.contains(sha) {
                result[sha] = dir.appendingPathComponent(sha)
            } else if let active = inFlightData[sha] {
                claimOriginal(sha)
                activeWaits.append((sha, active))
            } else {
                misses.append(sha)
            }
        }

        // Fast-path: everything already on disk -> zero actor scan, zero network!
        if activeWaits.isEmpty && misses.isEmpty {
            return result
        }

        let gen = clearGeneration
        var totalDelta: Int64 = 0
        let pendingQueue = misses

        // Download all misses (writing straight to disk off-actor inside each worker so downloads never stall on LRU eviction)
        // concurrently while awaiting any already-in-flight prefetch downloads.
        async let missResults: [(String, URL, Int64)] = {
            guard !pendingQueue.isEmpty else { return [] }
            var out: [(String, URL, Int64)] = []
            await withTaskGroup(of: (String, URL, Int64)?.self) { group in
                var nextIdx = 0
                let maxConcurrent = 6
                func enqueueNext() {
                    guard nextIdx < pendingQueue.count else { return }
                    let sha = pendingQueue[nextIdx]
                    nextIdx += 1
                    group.addTask(priority: .userInitiated) {
                        guard let data = try? await Self.downloadBytesWithColdFallback(sha256: sha, client: client) else {
                            return nil
                        }
                        let size = Int64(data.count)
                        guard size > 0, size <= Self.maxSingleOriginalBytes else { return nil }
                        let url = dir.appendingPathComponent(sha)
                        let oldSize = Self.fileSize(at: url)
                        if oldSize == size {
                            Self.touchFile(url)
                            return (sha, url, 0)
                        }
                        do {
                            try data.write(to: url, options: .atomic)
                            return (sha, url, size - oldSize)
                        } catch {
                            return nil
                        }
                    }
                }
                for _ in 0..<min(maxConcurrent, pendingQueue.count) { enqueueNext() }
                for await item in group {
                    enqueueNext()
                    if let item { out.append(item) }
                }
            }
            return out
        }()

        for (sha, task) in activeWaits {
            defer { releaseOriginalClaim(sha) }
            if let data = try? await task.value {
                let url = dir.appendingPathComponent(sha)
                if !FileManager.default.fileExists(atPath: url.path) {
                    let oldSize = Self.fileSize(at: url)
                    let size = Int64(data.count)
                    if size > 0, size <= Self.maxSingleOriginalBytes,
                       (try? data.write(to: url, options: .atomic)) != nil {
                        totalDelta += (size - oldSize)
                    }
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    result[sha] = url
                }
            }
        }

        let downloaded = await missResults
        for (sha, url, delta) in downloaded {
            result[sha] = url
            totalDelta += delta
        }

        if totalDelta != 0 && clearGeneration == gen {
            await ensureOriginalsLoaded()
            originalsBytes = max(0, originalsBytes + totalDelta)
            await evictOriginalsIfNeeded()
        }

        return result
    }

    // MARK: - Videos (Dedicated 1 GB LRU Bucket + Instant Range Streaming + Zero-RAM File Cache)

    private nonisolated func videoFileURL(sha256: String, ext: String) -> URL {
        let cleanExt = ext.isEmpty ? "mov" : ext.lowercased()
        return videoDir.appendingPathComponent("\(sha256).\(cleanExt)")
    }

    /// Fast disk check for a locally cached video file (refreshes LRU timestamp on hit).
    nonisolated func cachedVideoFileURL(sha256: String, ext: String) -> URL? {
        let fm = FileManager.default
        let primary = videoFileURL(sha256: sha256, ext: ext)
        if fm.fileExists(atPath: primary.path) {
            Self.touchFile(primary)
            return primary
        }
        for fallbackExt in ["mov", "mp4", "m4v"] where fallbackExt != ext.lowercased() {
            let candidate = videoFileURL(sha256: sha256, ext: fallbackExt)
            if fm.fileExists(atPath: candidate.path) {
                Self.touchFile(candidate)
                return candidate
            }
        }
        return nil
    }

    /// Zero-bandwidth write-through into the 1 GB videos LRU cache right after uploading/syncing a video.
    func storeVideoIfEligible(
        from sourceURL: URL,
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        sortDate: Date?,
        alwaysCache: Bool = false
    ) async {
        guard sizeBytes > 0, sizeBytes <= Self.maxSingleVideoBytes else { return }
        await ensureVideosLoaded()
        if !alwaysCache {
            let isRecent = sortDate.map { Date().timeIntervalSince($0) <= Self.recentWriteThroughWindow } ?? false
            let hasEarlyHeadroom = videosBytes < (Self.maxVideoBytes / 2)
            guard isRecent || hasEarlyHeadroom else { return }
        }
        let dst = videoFileURL(sha256: sha256, ext: ext)
        let delta: Int64 = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let oldSize = Self.fileSize(at: dst)
            if oldSize == sizeBytes {
                Self.touchFile(dst)
                return 0
            }
            try? fm.removeItem(at: dst)
            do {
                try fm.linkItem(at: sourceURL, to: dst)
                Self.touchFile(dst)
                return sizeBytes - oldSize
            } catch {
                do {
                    try fm.copyItem(at: sourceURL, to: dst)
                    Self.touchFile(dst)
                    return sizeBytes - oldSize
                } catch {
                    return 0
                }
            }
        }.value
        if delta != 0 {
            videosBytes = max(0, videosBytes + delta)
            await evictVideosIfNeeded()
        }
    }

    func invalidateVideoOrder(sha256: String) {
        cachedVideoOrders.removeValue(forKey: sha256)
    }

    private func validCachedVideoOrder(for sha256: String) -> DownloadOrder? {
        guard let entry = cachedVideoOrders[sha256] else { return nil }
        let now = Date()
        if let exp = entry.order.expiryDate {
            if exp.timeIntervalSince(now) > 120 { return entry.order }
        } else if now.timeIntervalSince(entry.fetchedAt) < 20 * 60 {
            return entry.order
        }
        cachedVideoOrders.removeValue(forKey: sha256)
        return nil
    }

    /// Resolves optimal video playback without double-downloading:
    /// - Already cached in `videos/`: 0 ms local file.
    /// - Small clips (<= 10 MB): download once directly to disk (1× bandwidth, instant scrub/loop).
    /// - Larger videos (> 10 MB): immediate HTTP Range streaming with zero competing background traffic
    ///   (VideoPageViewController triggers `cacheVideoDeferred` only after smooth playback starts).
    func resolveVideoPlayback(
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        forceOrderUp: Bool = false,
        client: FLDSMDFRClient
    ) async throws -> VideoPlaybackSource {
        if let local = cachedVideoFileURL(sha256: sha256, ext: ext) {
            return .localFile(local)
        }

        let order: DownloadOrder
        let usedCachedCold: Bool
        if forceOrderUp {
            cachedVideoOrders.removeValue(forKey: sha256)
            let fetched = try await client.orderUp(sha256: sha256)
            cachedVideoOrders[sha256] = (fetched, Date())
            order = fetched
            usedCachedCold = false
        } else if let cached = validCachedVideoOrder(for: sha256) {
            order = cached
            usedCachedCold = true
        } else {
            order = client.directBlobOrder(sha256: sha256)
            usedCachedCold = false
        }

        if sizeBytes > 0 && sizeBytes <= Self.directLocalVideoLimit {
            let gen = clearGeneration
            if let local = try? await downloadVideoFileWithFallback(
                sha256: sha256,
                ext: ext,
                sizeBytes: sizeBytes,
                initialOrder: order,
                allowFallbackToOrderUp: !forceOrderUp,
                usedCachedOrder: usedCachedCold,
                client: client,
                startGen: gen
            ) {
                return .localFile(local)
            }
        }

        return .remoteStream(order)
    }

    /// Deferred low-priority background cache fill called ONLY after AVPlayer is already smoothly playing.
    /// Coalesces in `inFlightVideoFiles` so tapping Share/Save mid-watch reuses the in-progress download,
    /// while cancelling cleanly if the user swipes away early and nobody else claimed the download.
    func cacheVideoDeferred(
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        order: DownloadOrder,
        client: FLDSMDFRClient
    ) async -> URL? {
        guard sizeBytes > 0, sizeBytes <= Self.backgroundCacheVideoLimit, !Task.isCancelled else { return nil }
        return try? await downloadAndCacheVideo(
            sha256: sha256,
            ext: ext,
            sizeBytes: sizeBytes,
            order: order,
            lowPriority: true,
            client: client,
            startGen: clearGeneration
        )
    }

    private func cancelUnclaimedVideoDownload(sha256: String, task: Task<URL, Error>) {
        // If Share/Save claimed this download, let it keep running to completion instead of killing it.
        guard !claimedVideoDownloads.contains(sha256) else { return }
        if inFlightVideoFiles[sha256] == task {
            task.cancel()
        }
    }

    /// Ensures a video file is on local disk (0 RAM streaming via URLSession.download) for Share / Save to Device.
    func fetchVideoFileURL(
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        client: FLDSMDFRClient
    ) async throws -> URL {
        if let local = cachedVideoFileURL(sha256: sha256, ext: ext) {
            return local
        }
        if let active = inFlightVideoFiles[sha256] {
            claimedVideoDownloads.insert(sha256)
            defer { claimedVideoDownloads.remove(sha256) }
            return try await active.value
        }

        let usedCachedOrder: Bool
        let order: DownloadOrder
        if let cached = validCachedVideoOrder(for: sha256) {
            order = cached
            usedCachedOrder = true
        } else {
            order = client.directBlobOrder(sha256: sha256)
            usedCachedOrder = false
        }

        let gen = clearGeneration
        return try await downloadVideoFileWithFallback(
            sha256: sha256,
            ext: ext,
            sizeBytes: sizeBytes,
            initialOrder: order,
            allowFallbackToOrderUp: true,
            usedCachedOrder: usedCachedOrder,
            client: client,
            startGen: gen
        )
    }

    private func downloadVideoFileWithFallback(
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        initialOrder: DownloadOrder,
        allowFallbackToOrderUp: Bool,
        usedCachedOrder: Bool,
        lowPriority: Bool = false,
        client: FLDSMDFRClient,
        startGen: UInt64
    ) async throws -> URL {
        do {
            return try await downloadAndCacheVideo(
                sha256: sha256,
                ext: ext,
                sizeBytes: sizeBytes,
                order: initialOrder,
                lowPriority: lowPriority,
                client: client,
                startGen: startGen
            )
        } catch CloudError.httpError(let code, _)
            where allowFallbackToOrderUp && (code == 404 || (usedCachedOrder && (code == 401 || code == 403))) {
            cachedVideoOrders.removeValue(forKey: sha256)
            let fresh = try await client.orderUp(sha256: sha256)
            cachedVideoOrders[sha256] = (fresh, Date())
            return try await downloadAndCacheVideo(
                sha256: sha256,
                ext: ext,
                sizeBytes: sizeBytes,
                order: fresh,
                lowPriority: lowPriority,
                client: client,
                startGen: startGen
            )
        }
    }

    private func downloadAndCacheVideo(
        sha256: String,
        ext: String,
        sizeBytes: Int64,
        order: DownloadOrder,
        lowPriority: Bool,
        client: FLDSMDFRClient,
        startGen: UInt64
    ) async throws -> URL {
        if let local = cachedVideoFileURL(sha256: sha256, ext: ext) {
            return local
        }
        if let active = inFlightVideoFiles[sha256] {
            if !lowPriority {
                claimedVideoDownloads.insert(sha256)
            }
            defer {
                if !lowPriority { claimedVideoDownloads.remove(sha256) }
            }
            return try await active.value
        }

        let shouldPersist = sizeBytes <= Self.maxSingleVideoBytes
        let cleanExt = ext.isEmpty ? "mov" : ext.lowercased()
        let finalURL = shouldPersist
            ? videoFileURL(sha256: sha256, ext: cleanExt)
            : FileManager.default.temporaryDirectory.appendingPathComponent("barely-video-dl-\(UUID().uuidString).\(cleanExt)")
        let partURL = FileManager.default.temporaryDirectory.appendingPathComponent("barely-video-part-\(UUID().uuidString).\(cleanExt)")
        let oldSize = shouldPersist ? Self.fileSize(at: finalURL) : 0

        let task = Task<URL, Error>(priority: lowPriority ? .background : .userInitiated) {
            defer { try? FileManager.default.removeItem(at: partURL) }
            try await client.downloadToFile(order: order, destinationURL: partURL, lowPriority: lowPriority)
            try Task.checkCancellation()
            let fm = FileManager.default
            try? fm.removeItem(at: finalURL)
            try fm.moveItem(at: partURL, to: finalURL)
            Self.touchFile(finalURL)
            return finalURL
        }

        inFlightVideoFiles[sha256] = task
        if !lowPriority {
            claimedVideoDownloads.insert(sha256)
        }
        do {
            let url: URL
            if lowPriority {
                url = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    Task { await self.cancelUnclaimedVideoDownload(sha256: sha256, task: task) }
                }
            } else {
                url = try await task.value
            }
            if inFlightVideoFiles[sha256] == task {
                inFlightVideoFiles.removeValue(forKey: sha256)
                claimedVideoDownloads.remove(sha256)
            }
            if shouldPersist && clearGeneration == startGen {
                await ensureVideosLoaded()
                let delta = Self.fileSize(at: url) - oldSize
                if delta != 0 {
                    videosBytes = max(0, videosBytes + delta)
                    await evictVideosIfNeeded()
                }
            }
            return url
        } catch {
            if inFlightVideoFiles[sha256] == task {
                inFlightVideoFiles.removeValue(forKey: sha256)
                claimedVideoDownloads.remove(sha256)
            }
            throw error
        }
    }

    /// Pre-caches small ±1 video clips (<= 40 MB) into `videos/` directly via 1-RTT GET /blobs/{sha256}.
    func prefetchNearbyVideos(
        entries: [(sha256: String, ext: String, sizeBytes: Int64, preloadDisk: Bool)],
        client: FLDSMDFRClient
    ) async {
        guard !entries.isEmpty, !Task.isCancelled else { return }
        let gen = clearGeneration
        for entry in entries where entry.preloadDisk && entry.sizeBytes > 0 && entry.sizeBytes <= Self.prefetchSmallVideoLimit {
            guard !Task.isCancelled else { return }
            if cachedVideoFileURL(sha256: entry.sha256, ext: entry.ext) != nil { continue }
            if inFlightVideoFiles[entry.sha256] != nil { continue }
            let cached = validCachedVideoOrder(for: entry.sha256)
            let order = cached ?? client.directBlobOrder(sha256: entry.sha256)
            _ = try? await downloadVideoFileWithFallback(
                sha256: entry.sha256,
                ext: entry.ext,
                sizeBytes: entry.sizeBytes,
                initialOrder: order,
                allowFallbackToOrderUp: true,
                usedCachedOrder: cached != nil,
                lowPriority: true,
                client: client,
                startGen: gen
            )
        }
    }

    func stats() async -> CacheStats {
        await ensureOriginalsLoaded()
        await ensureVideosLoaded()
        let tDir = thumbDir
        let thumbsTotal: Int64 = await Task.detached(priority: .utility) {
            Self.scanDirectoryBytesOffActor(tDir)
        }.value
        return CacheStats(thumbsBytes: thumbsTotal, originalsBytes: originalsBytes, videosBytes: videosBytes)
    }

    func clear() {
        clearGeneration &+= 1
        networkPumpTask?.cancel()
        networkPumpTask = nil
        pendingNetworkSHAs.removeAll()
        pendingNetworkSet.removeAll()
        inFlightNetworkSHAs.removeAll()
        for (_, waiters) in networkWaiters {
            for w in waiters { w.cont.resume(returning: nil) }
        }
        networkWaiters.removeAll()
        for task in inFlightData.values { task.cancel() }
        inFlightData.removeAll()
        activeOriginalClaimCounts.removeAll()
        for task in inFlightImages.values { task.cancel() }
        inFlightImages.removeAll()
        for task in inFlightVideoFiles.values { task.cancel() }
        inFlightVideoFiles.removeAll()
        claimedVideoDownloads.removeAll()
        cachedVideoOrders.removeAll()
        thumbMemory.removeAll()
        originalMemory.removeAll()

        let root = rootDir
        let tDir = thumbDir
        let oDir = originalDir
        let vDir = videoDir
        originalsBytes = 0
        originalsInitialized = true
        originalsScanTask?.cancel()
        originalsScanTask = nil
        videosBytes = 0
        videosInitialized = true
        videosScanTask?.cancel()
        videosScanTask = nil

        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: tDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: oDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: vDir, withIntermediateDirectories: true)
    }

    // MARK: - Bounded Originals LRU Disk Internals

    private func ensureOriginalsLoaded() async {
        guard !originalsInitialized else { return }
        if let scan = originalsScanTask {
            _ = await scan.value
            return
        }
        let root = rootDir
        let oDir = originalDir
        let shouldCleanLegacy = !UserDefaults.standard.bool(forKey: Self.legacyCleanedKey)

        let task = Task.detached(priority: .utility) { () -> Int64 in
            if shouldCleanLegacy {
                if let rootEntries = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey]
                ) {
                    for url in rootEntries {
                        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if !isDir { try? FileManager.default.removeItem(at: url) }
                    }
                }
                UserDefaults.standard.set(true, forKey: Self.legacyCleanedKey)
            }
            return Self.scanDirectoryBytesOffActor(oDir)
        }
        originalsScanTask = task
        let scanned = await task.value
        if !originalsInitialized {
            originalsBytes = scanned
            originalsInitialized = true
        }
        originalsScanTask = nil
    }

    private func writeOriginalToDisk(_ data: Data, for sha256: String) async {
        await ensureOriginalsLoaded()
        let size = Int64(data.count)
        guard size > 0, size <= Self.maxSingleOriginalBytes else { return }

        let url = originalDir.appendingPathComponent(sha256)
        let delta: Int64 = await Task.detached(priority: .utility) {
            let oldSize = Self.fileSize(at: url)
            if oldSize == size {
                Self.touchFile(url)
                return 0
            }
            do {
                try data.write(to: url, options: .atomic)
                return size - oldSize
            } catch {
                return 0
            }
        }.value

        if delta != 0 {
            originalsBytes = max(0, originalsBytes + delta)
            await evictOriginalsIfNeeded()
        }
    }

    private func evictOriginalsIfNeeded() async {
        guard originalsBytes > Self.maxOriginalBytes else { return }
        originalsBytes = await Self.evictLRU(in: originalDir, limitBytes: Self.maxOriginalBytes)
    }

    // MARK: - Bounded Videos LRU Disk Internals

    private func ensureVideosLoaded() async {
        guard !videosInitialized else { return }
        if let scan = videosScanTask {
            _ = await scan.value
            return
        }
        let vDir = videoDir
        let task = Task.detached(priority: .utility) { () -> Int64 in
            Self.scanDirectoryBytesOffActor(vDir)
        }
        videosScanTask = task
        let scanned = await task.value
        if !videosInitialized {
            videosBytes = scanned
            videosInitialized = true
        }
        videosScanTask = nil
    }

    private func evictVideosIfNeeded() async {
        guard videosBytes > Self.maxVideoBytes else { return }
        videosBytes = await Self.evictLRU(in: videoDir, limitBytes: Self.maxVideoBytes)
    }

    private nonisolated static func evictLRU(in dir: URL, limitBytes: Int64) async -> Int64 {
        let target = Int64(Double(limitBytes) * 0.90)
        return await Task.detached(priority: .utility) {
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else {
                return 0
            }
            let entries: [(URL, Int64, Date)] = urls.compactMap { url in
                guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                      let size = vals.fileSize else { return nil }
                return (url, Int64(size), vals.contentModificationDate ?? .distantPast)
            }.sorted { $0.2 < $1.2 }

            var total = entries.reduce(Int64(0)) { $0 + $1.1 }
            for (url, size, _) in entries {
                guard total > target else { break }
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    total -= size
                }
            }
            return max(0, total)
        }.value
    }

    private nonisolated static func writeCASFileIfNeeded(data: Data, to url: URL) {
        let size = Int64(data.count)
        if fileSize(at: url) == size { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func scanDirectoryBytesOffActor(_ dir: URL) -> Int64 {
        var total: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return 0 }

        for case let url as URL in enumerator {
            autoreleasepool {
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    private nonisolated static func touchFile(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private nonisolated static func memoryCost(for image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }
}
