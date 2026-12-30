import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@Observable
@MainActor
final class GalleryModel {
    var items: [CloudItem] = [] {
        didSet { rebuildDerived() }
    }
    var sections: [(title: String, items: [CloudItem])] = []
    @ObservationIgnored var itemDates: [String: Date] = [:]
    @ObservationIgnored var itemIndexByID: [String: Int] = [:]
    @ObservationIgnored var itemDurationLabels: [String: String] = [:]
    @ObservationIgnored private var itemMonthKey: [String: String] = [:]
    var totalCount: Int = 0
    var nextCursor: String?
    var health: HealthStatus?
    var isLoading = false
    var isConnected = false
    var uploadBanner: String?
    var errorMessage: String?
    var cacheEpoch: Int = 0
    var dataRevision: Int = 0
    let sync = CameraRollSyncManager()

    var displayCount: Int { max(totalCount, items.count) }
    var isUploadingManually: Bool { isUploadWorkerRunning }

    private static let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    private var isFetchingPage = false
    private var hydrateTask: Task<Void, Never>?
    private var saveCacheTask: Task<Void, Never>?
    private var uploadQueue: [PhotosPickerItem] = []
    private var isUploadWorkerRunning = false
    private var uploadTotal = 0
    private var uploadFinished = 0
    private var uploadSucceeded = 0
    private var uploadGeneration = 0
    private static let itemsCacheURL: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("barely_items_cache.json")
    }()

    init() {
        let url = Self.itemsCacheURL
        Task { [weak self] in
            let cached: [CloudItem]? = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode([CloudItem].self, from: data)
            }.value
            guard let self, let cached, !cached.isEmpty, self.items.isEmpty else { return }
            self.items = cached
        }
    }

    func makeClient() -> FLDSMDFRClient {
        FLDSMDFRClient(baseURL: CloudSettings.serverURL, token: CloudSettings.apiToken)
    }

    func refresh() async {
        isLoading = items.isEmpty
        errorMessage = nil
        hydrateTask?.cancel()
        hydrateTask = nil
        let client = makeClient()

        Task {
            if let h = try? await client.health() {
                health = h
                isConnected = true
            }
        }

        do {
            let page = try await client.listItems(app: "barely", limit: 500, cursor: nil)
            let serverTotal = page.totalCount ?? max(totalCount, page.items.count)
            totalCount = serverTotal
            isConnected = true
            isLoading = false

            let hasCachedTail: Bool
            if let cutoff = page.items.last?.sortTime, items.count > page.items.count {
                let pageIDs = Set(page.items.map(\.id))
                let tail = items.filter { !pageIDs.contains($0.id) && $0.sortTime < cutoff }
                hasCachedTail = !tail.isEmpty
                items = page.items + tail
            } else {
                hasCachedTail = false
                items = page.items
            }
            nextCursor = page.nextCursor
            scheduleSaveItemsCache(immediate: false)

            if let cursor = page.nextCursor, (!hasCachedTail || items.count != serverTotal) {
                hydrateRemainingPages(startingAt: cursor, client: client, reconcileTail: hasCachedTail && items.count != serverTotal)
            }
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func hydrateRemainingPages(startingAt startCursor: String, client: FLDSMDFRClient, reconcileTail: Bool) {
        hydrateTask?.cancel()
        hydrateTask = Task { [weak self] in
            var cursor: String? = startCursor
            var collected: [CloudItem] = []
            var allRemoteTail: [CloudItem] = []
            var lastCursor: String? = startCursor

            while let cur = cursor, !Task.isCancelled {
                await ScrollActivityGate.shared.waitIfScrolling()
                guard !Task.isCancelled else { return }

                let pageResult: ItemsPage? = await Task.detached(priority: .utility) {
                    try? await client.listItems(app: "barely", limit: 500, cursor: cur)
                }.value
                guard let page = pageResult, !Task.isCancelled else { return }

                collected.append(contentsOf: page.items)
                if reconcileTail {
                    allRemoteTail.append(contentsOf: page.items)
                }
                cursor = page.nextCursor
                lastCursor = page.nextCursor

                if !reconcileTail && (collected.count >= 2000 || cursor == nil) {
                    guard let self, !Task.isCancelled else { return }
                    let fresh = collected.filter { self.itemIndexByID[$0.id] == nil }
                    collected.removeAll(keepingCapacity: true)
                    if !fresh.isEmpty {
                        self.mergeSortedItems(fresh)
                    }
                    self.nextCursor = lastCursor
                }
                if page.items.isEmpty { break }
            }

            guard let self, !Task.isCancelled else { return }
            if reconcileTail, !allRemoteTail.isEmpty {
                let tailIDs = Set(allRemoteTail.map(\.id))
                let firstCutoff = allRemoteTail.first?.sortTime ?? ""
                let head = self.items.filter { !tailIDs.contains($0.id) && $0.sortTime >= firstCutoff }
                var combined = head + allRemoteTail
                combined.sort { ($0.sortTime, $0.id) > ($1.sortTime, $1.id) }
                self.items = combined
                self.nextCursor = nil
            } else if !collected.isEmpty {
                let fresh = collected.filter { self.itemIndexByID[$0.id] == nil }
                if !fresh.isEmpty {
                    self.mergeSortedItems(fresh)
                }
                self.nextCursor = lastCursor
            }
            self.scheduleSaveItemsCache(immediate: true)
        }
    }

    private func mergeSortedItems(_ incoming: [CloudItem]) {
        guard !incoming.isEmpty else { return }
        if let lastExisting = items.last, let firstIncoming = incoming.first,
           (lastExisting.sortTime, lastExisting.id) > (firstIncoming.sortTime, firstIncoming.id) {
            var merged = items
            merged.append(contentsOf: incoming)
            items = merged
        } else {
            var merged = items
            merged.append(contentsOf: incoming)
            merged.sort { ($0.sortTime, $0.id) > ($1.sortTime, $1.id) }
            items = merged
        }
    }

    private func scheduleSaveItemsCache(immediate: Bool) {
        saveCacheTask?.cancel()
        let snapshot = Array(items.prefix(10_000))
        let url = Self.itemsCacheURL
        saveCacheTask = Task.detached(priority: .utility) {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
            }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func clearItemsCache() {
        hydrateTask?.cancel()
        saveCacheTask?.cancel()
        try? FileManager.default.removeItem(at: Self.itemsCacheURL)
        cacheEpoch += 1
    }

    func item(forID id: String) -> CloudItem? {
        guard let idx = itemIndexByID[id], idx < items.count, items[idx].id == id else { return nil }
        return items[idx]
    }

    func loadMore() async {
        guard let cursor = nextCursor, !isFetchingPage, hydrateTask == nil else { return }
        isFetchingPage = true
        defer { isFetchingPage = false }

        let client = makeClient()
        if let page = try? await client.listItems(app: "barely", limit: 500, cursor: cursor) {
            let fresh = page.items.filter { itemIndexByID[$0.id] == nil }
            if !fresh.isEmpty {
                mergeSortedItems(fresh)
                scheduleSaveItemsCache(immediate: false)
            }
            nextCursor = page.nextCursor
            if let serverTotal = page.totalCount {
                totalCount = serverTotal
            }
        }
    }

    func loadMoreIfNeeded(current item: CloudItem, columns: Int = 3) async {
        guard nextCursor != nil, !isFetchingPage, hydrateTask == nil,
              let idx = itemIndexByID[item.id],
              idx >= max(0, items.count - max(180, columns * 25)) else { return }
        await loadMore()
    }

    func upload(pickerItems: [PhotosPickerItem]) async {
        guard !pickerItems.isEmpty else { return }
        uploadQueue.append(contentsOf: pickerItems)
        uploadTotal += pickerItems.count
        uploadGeneration += 1
        uploadBanner = "Uploading \(uploadFinished) / \(uploadTotal)..."

        guard !isUploadWorkerRunning else { return }
        isUploadWorkerRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        await sync.suspendForManualUpload()
        defer {
            isUploadWorkerRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
            sync.resumeAfterManualUpload()
        }

        let client = makeClient()
        let batcher = MealPassBatcher(client: client, maxBatchSize: 10)
        let startTime = Date()
        var totalBytes: Int64 = 0

        struct UploadOutcome: Sendable {
            let entry: CreateItemEntry
            let commits: [BlobCommit]
            let bytes: Int64
            let assetLocalID: String?
        }

        var pendingEntries: [CreateItemEntry] = []
        var pendingCommits: [BlobCommit] = []
        var pendingAssetIDs: [String] = []

        @MainActor func flushPending() async {
            guard !pendingEntries.isEmpty else { return }
            let committed = await commitBatch(entries: pendingEntries, commits: pendingCommits, client: client)
            uploadSucceeded += committed
            if committed > 0 && !pendingAssetIDs.isEmpty {
                await SyncedAssetsStore.shared.markSynced(pendingAssetIDs)
            }
            pendingEntries.removeAll(keepingCapacity: true)
            pendingCommits.removeAll(keepingCapacity: true)
            pendingAssetIDs.removeAll(keepingCapacity: true)
        }

        let setSingleVideoBanner: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in
                guard let self, self.uploadTotal == 1 else { return }
                self.uploadBanner = text
            }
        }
        let setVideoProgressBanner: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in
                guard let self, self.isUploadWorkerRunning else { return }
                self.uploadBanner = text
            }
        }

        while !uploadQueue.isEmpty {
            await withTaskGroup(of: Result<UploadOutcome, Error>?.self) { group in
                let maxWorkers = 5
                var inFlight = 0

                @MainActor func fillSlots() {
                    while inFlight < maxWorkers, !uploadQueue.isEmpty {
                        let picked = uploadQueue.removeFirst()
                        inFlight += 1
                        group.addTask(priority: .userInitiated) {
                            do {
                                let isMovie = picked.supportedContentTypes.contains {
                                    $0.conforms(to: .movie) || $0.conforms(to: .video)
                                }
                                if isMovie {
                                    return try await DecodeLimiter.videoForeground.withAsyncPermit {
                                        let (imported, prepared, importSec, prepSec): (VideoFileTransferable, PreparedVideo, Double, Double) =
                                            try await DecodeLimiter.videoPrep.withAsyncPermit {
                                                let tImport = Date()
                                                setSingleVideoBanner("Importing video...")
                                                guard let imp = try await picked.loadTransferable(type: VideoFileTransferable.self) else {
                                                    throw CancellationError()
                                                }
                                                let impSec = Date().timeIntervalSince(tImport)
                                                setSingleVideoBanner("Preparing video...")
                                                let tPrep = Date()
                                                do {
                                                    let prep = try await MediaPrep.prepareVideo(
                                                        fileURL: imp.fileURL,
                                                        contentType: picked.supportedContentTypes.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })
                                                    )
                                                    return (imp, prep, impSec, Date().timeIntervalSince(tPrep))
                                                } catch {
                                                    try? FileManager.default.removeItem(at: imp.fileURL)
                                                    throw error
                                                }
                                            }
                                        defer { try? FileManager.default.removeItem(at: imported.fileURL) }

                                        await BlobCache.shared.store(
                                            data: prepared.thumbData,
                                            for: prepared.thumbSHA256
                                        )
                                        let (entry, commits): (CreateItemEntry, [BlobCommit]) =
                                            try await DecodeLimiter.videoUpload.withAsyncPermit {
                                                let tUp = Date()
                                                let res = try await client.uploadPreparedVideo(
                                                    prepared,
                                                    batcher: batcher,
                                                    onProgress: { sent, total in
                                                        let pct = total > 0 ? Int((Double(sent) / Double(total) * 100).rounded()) : 0
                                                        let sentStr = formatBytes(sent)
                                                        let totStr = formatBytes(total)
                                                        setVideoProgressBanner("Uploading video \(pct)% (\(sentStr) / \(totStr))")
                                                    }
                                                )
                                                let upSec = max(0.01, Date().timeIntervalSince(tUp))
                                                let mb = Double(prepared.sizeBytes) / 1e6
                                                print(String(format: "[Barely Video Upload] %.1f MB — import %.1fs, prep %.1fs, upload %.1fs (%.2f MB/s)", mb, importSec, prepSec, upSec, mb / upSec))
                                                return res
                                            }
                                        return .success(UploadOutcome(
                                            entry: entry,
                                            commits: commits,
                                            bytes: Int64(prepared.sizeBytes) + Int64(prepared.thumbData.count),
                                            assetLocalID: picked.itemIdentifier
                                        ))
                                    }
                                } else {
                                    guard let data = try? await picked.loadTransferable(type: Data.self) else {
                                        return nil
                                    }
                                    let prepared = try await MediaPrep.prepare(
                                        data: data,
                                        contentType: picked.supportedContentTypes.first
                                    )
                                    await BlobCache.shared.store(
                                        data: prepared.thumbData,
                                        for: prepared.thumbSHA256
                                    )
                                    await BlobCache.shared.storeOriginalIfEligible(
                                        data: prepared.originalData,
                                        for: prepared.originalSHA256,
                                        sortDate: nil,
                                        alwaysCache: true
                                    )
                                    if let downData = prepared.downsampledData, let downSHA = prepared.downsampledSHA256 {
                                        await BlobCache.shared.storeOriginalIfEligible(
                                            data: downData,
                                            for: downSHA,
                                            sortDate: nil,
                                            alwaysCache: true
                                        )
                                    }
                                    let (entry, commits) = try await client.uploadPreparedBlobs(prepared, batcher: batcher)
                                    let uploadedDownBytes = Int64(prepared.downsampledData?.count ?? 0)
                                    return .success(UploadOutcome(
                                        entry: entry,
                                        commits: commits,
                                        bytes: Int64(prepared.originalData.count + prepared.thumbData.count) + uploadedDownBytes,
                                        assetLocalID: picked.itemIdentifier
                                    ))
                                }
                            } catch {
                                return .failure(error)
                            }
                        }
                    }
                }

                fillSlots()

                for await result in group {
                    inFlight -= 1
                    fillSlots()
                    uploadFinished += 1
                    uploadBanner = "Uploading \(uploadFinished) / \(uploadTotal)..."

                    switch result {
                    case .success(let out):
                        totalBytes += out.bytes
                        pendingEntries.append(out.entry)
                        pendingCommits.append(contentsOf: out.commits)
                        if let localID = out.assetLocalID {
                            pendingAssetIDs.append(localID)
                        }
                        if out.entry.kind == "video" || pendingEntries.count >= 6 {
                            await flushPending()
                            fillSlots()
                        }
                    case .failure(let err):
                        if !FLDSMDFRClient.isCancellation(err) {
                            errorMessage = "Upload failed: \(err.localizedDescription)"
                        }
                    case nil:
                        break
                    }
                }
            }

            await flushPending()
        }

        let finalSucceeded = uploadSucceeded
        let elapsed = max(0.01, Date().timeIntervalSince(startTime))
        let mb = Double(totalBytes) / 1_000_000.0
        let mbps = (mb * 8.0) / elapsed
        print(String(format: "[Barely Upload] %d items (%.1f MB) in %.1fs (%.2f MB/s · %.1f Mbps)", finalSucceeded, mb, elapsed, mb / elapsed, mbps))

        uploadTotal = 0
        uploadFinished = 0
        uploadSucceeded = 0

        let doneGen = uploadGeneration
        uploadBanner = finalSucceeded > 0 ? "Uploaded \(finalSucceeded) item\(finalSucceeded == 1 ? "" : "s")" : nil
        health = try? await client.health()
        try? await Task.sleep(for: .seconds(2))
        if uploadGeneration == doneGen {
            uploadBanner = nil
        }
    }

    func commitBatch(
        entries: [CreateItemEntry],
        commits: [BlobCommit],
        client: FLDSMDFRClient,
        fromHistoricalSync: Bool = false
    ) async -> Int {
        do {
            let resp = try await client.createItemsBatch(
                BatchCreateItemsRequest(items: entries, blobs: commits)
            )
            let created = resp.items
            if let serverTotal = resp.totalCount {
                totalCount = serverTotal
            } else {
                totalCount = max(totalCount, items.count + created.count)
            }

            let oldestLoaded = (fromHistoricalSync && items.count >= 250 && nextCursor != nil) ? items.last?.sortTime : nil
            let fresh = created.filter { item in
                guard itemIndexByID[item.id] == nil else { return false }
                if let cutoff = oldestLoaded, item.sortTime < cutoff {
                    return false
                }
                return true
            }
            if !fresh.isEmpty {
                mergeSortedItems(fresh)
                scheduleSaveItemsCache(immediate: false)
            }
            return created.count
        } catch is CancellationError {
            return 0
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return 0
        } catch {
            errorMessage = "Upload failed: \(error.localizedDescription)"
            return 0
        }
    }

    func removeLocal(_ item: CloudItem) -> Int? {
        guard let idx = itemIndexByID[item.id], idx < items.count, items[idx].id == item.id else { return nil }
        items.remove(at: idx)
        if totalCount > 0 { totalCount -= 1 }
        scheduleSaveItemsCache(immediate: false)
        return idx
    }

    func confirmDelete(_ item: CloudItem, restoreAt idx: Int) async throws {
        do {
            try await makeClient().deleteItem(id: item.id)
        } catch {
            let restoreIdx = min(idx, items.count)
            items.insert(item, at: restoreIdx)
            totalCount += 1
            scheduleSaveItemsCache(immediate: false)
            throw error
        }
    }

    func removeLocalBatch(ids: Set<String>) -> [(Int, CloudItem)] {
        var removed: [(Int, CloudItem)] = []
        for (idx, item) in items.enumerated() where ids.contains(item.id) {
            removed.append((idx, item))
        }
        guard !removed.isEmpty else { return [] }
        items.removeAll { ids.contains($0.id) }
        totalCount = max(items.count, totalCount - removed.count)
        scheduleSaveItemsCache(immediate: false)
        return removed
    }

    func confirmDeleteBatch(_ removed: [(Int, CloudItem)]) async throws {
        let ids = removed.map { $0.1.id }
        guard !ids.isEmpty else { return }
        do {
            try await makeClient().deleteItems(ids: ids)
        } catch {
            var restored = items
            for (idx, item) in removed {
                restored.insert(item, at: min(idx, restored.count))
            }
            items = restored
            totalCount += removed.count
            scheduleSaveItemsCache(immediate: false)
            throw error
        }
    }

    private func rebuildDerived() {
        var order: [String] = []
        var buckets: [String: [CloudItem]] = [:]
        var dates: [String: Date] = [:]
        var monthKeys: [String: String] = [:]
        var indices: [String: Int] = [:]
        var durationLabels: [String: String] = [:]
        dates.reserveCapacity(items.count)
        monthKeys.reserveCapacity(items.count)
        indices.reserveCapacity(items.count)

        let cal = Calendar.current
        for (idx, item) in items.enumerated() {
            indices[item.id] = idx
            let d = itemDates[item.id] ?? item.parsedDate
            dates[item.id] = d
            if item.isVideo {
                if let cached = itemDurationLabels[item.id] {
                    durationLabels[item.id] = cached
                } else if let dur = item.parsedMetadata?.duration, dur > 0 {
                    durationLabels[item.id] = CloudItem.formatDuration(dur)
                } else {
                    durationLabels[item.id] = "0:00"
                }
            }
            let key: String
            if let cachedKey = itemMonthKey[item.id] {
                key = cachedKey
            } else if d == .distantPast {
                key = "Undated"
            } else {
                let c = cal.dateComponents([.year, .month], from: d)
                if let y = c.year, let m = c.month, (1...12).contains(m) {
                    key = "\(Self.monthNames[m - 1]) \(y)"
                } else {
                    key = "Undated"
                }
            }
            monthKeys[item.id] = key
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(item)
        }
        itemDates = dates
        itemMonthKey = monthKeys
        itemIndexByID = indices
        itemDurationLabels = durationLabels
        sections = order.map { ($0, buckets[$0] ?? []) }
        dataRevision &+= 1
    }
}
