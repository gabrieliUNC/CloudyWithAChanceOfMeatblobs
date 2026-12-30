import Foundation
import Photos
import Network
import Observation
import UIKit
import UniformTypeIdentifiers
import BackgroundTasks

final class PhotoLibraryObserverBridge: NSObject, PHPhotoLibraryChangeObserver {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) {
        self.handler = handler
        super.init()
    }
    func photoLibraryDidChange(_ change: PHChange) {
        handler()
    }
}

@Observable
@MainActor
final class CameraRollSyncManager {
    enum SyncStatus: Equatable {
        case disabled
        case permissionDenied
        case waitingForWiFi
        case scanning
        case syncing(done: Int, total: Int)
        case paused(remaining: Int)
        case upToDate
        case error(String)
    }

    private nonisolated static let enabledKey = "autoSyncEnabled"
    private nonisolated static let wifiOnlyKey = "wifiOnlySync"
    private nonisolated static let syncVideosKey = "syncVideosEnabled"

    var isEnabled: Bool
    var wifiOnly: Bool
    var syncVideos: Bool
    var status: SyncStatus = .disabled
    var backedUpCount: Int = 0
    var existingLibraryCount: Int = 0
    var isOnWiFi: Bool = false
    var isOnline: Bool = false
    var activeVideoProgress: String?
    var lastBackgroundSummary: String? = BackgroundSyncScheduler.lastRunSummary()

    var isSyncing: Bool {
        if case .syncing = status { return true }
        if case .scanning = status { return true }
        return false
    }

    private weak var model: GalleryModel?
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.cloudy.barely.netmon")
    private var hasReceivedNetworkState = false
    private var observer: PhotoLibraryObserverBridge?
    private var syncTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var bgGraceTaskID: UIBackgroundTaskIdentifier = .invalid
    private var isInBackground = false
    private var userPaused = false
    private var suspendedForManualUpload = false
    private var started = false

    init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if UserDefaults.standard.object(forKey: Self.wifiOnlyKey) == nil {
            self.wifiOnly = true
        } else {
            self.wifiOnly = UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        }
        if UserDefaults.standard.object(forKey: Self.syncVideosKey) == nil {
            self.syncVideos = true
        } else {
            self.syncVideos = UserDefaults.standard.bool(forKey: Self.syncVideosKey)
        }
        self.status = isEnabled ? .upToDate : .disabled
    }

    func bootstrap(model: GalleryModel) async {
        self.model = model
        guard !started else { return }
        started = true

        startNetworkMonitor()
        await refreshCounts()

        if isEnabled {
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if auth == .authorized || auth == .limited {
                registerObserverIfNeeded()
                BackgroundSyncScheduler.scheduleIfEnabled(hasMoreHint: false)
                lastBackgroundSummary = BackgroundSyncScheduler.lastRunSummary()
                if hasReceivedNetworkState {
                    triggerSync()
                }
            } else {
                status = .permissionDenied
            }
        }
    }

    func onForeground(model: GalleryModel) {
        self.model = model
        isInBackground = false
        endBackgroundGraceTask()
        CloudSettings.migrateKeychainAccessibilityIfNeeded()
        lastBackgroundSummary = BackgroundSyncScheduler.lastRunSummary()

        let bgAddedPhotos = BackgroundSyncScheduler.consumePendingForegroundRefresh()
        Task {
            await refreshCounts()
            if bgAddedPhotos {
                await model.refresh()
            }
        }

        guard isEnabled, !userPaused else { return }
        guard syncTask == nil else { return }
        scheduleDebouncedSync()
    }

    func onBackground() {
        isInBackground = true
        debounceTask?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        Task { await GeocodeCache.shared.flushNow() }
        BackgroundSyncScheduler.scheduleIfEnabled(hasMoreHint: isSyncing)
        lastBackgroundSummary = BackgroundSyncScheduler.lastRunSummary()

        if syncTask != nil {
            beginBackgroundGraceTask()
        } else {
            beginBackgroundGraceTask()
            Task { [weak self] in
                await SyncedAssetsStore.shared.flush()
                await MainActor.run { self?.endBackgroundGraceTask() }
            }
        }
    }

    private func beginBackgroundGraceTask() {
        endBackgroundGraceTask()
        bgGraceTaskID = UIApplication.shared.beginBackgroundTask(withName: "BarelySyncContinuation") { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleBackgroundGraceExpiration()
                }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        self?.handleBackgroundGraceExpiration()
                    }
                }
            }
        }
    }

    private func handleBackgroundGraceExpiration() {
        syncTask?.cancel()
        BackgroundSyncScheduler.scheduleIfEnabled(hasMoreHint: true)
        endBackgroundGraceTask()
    }

    private func endBackgroundGraceTask() {
        guard bgGraceTaskID != .invalid else { return }
        let id = bgGraceTaskID
        bgGraceTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    func setEnabled(_ enabled: Bool, model: GalleryModel) async {
        self.model = model
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)

        guard enabled else {
            userPaused = false
            syncTask?.cancel()
            syncTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
            unregisterObserver()
            BackgroundSyncScheduler.cancelAll()
            status = .disabled
            return
        }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            isEnabled = false
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            status = .permissionDenied
            return
        }

        registerObserverIfNeeded()
        userPaused = false

        let hadHistory = await SyncedAssetsStore.shared.hasBaselineOrHistory()
        if !hadHistory {
            let includeVideos = self.syncVideos
            let existingIDs = await Task.detached(priority: .userInitiated) {
                Self.fetchAllAssetIDs(includeVideos: includeVideos)
            }.value
            await SyncedAssetsStore.shared.recordBaseline(existingIDs)
        }

        await refreshCounts()
        BackgroundSyncScheduler.scheduleIfEnabled(hasMoreHint: false)
        lastBackgroundSummary = BackgroundSyncScheduler.lastRunSummary()
        triggerSync()
    }

    func setWiFiOnly(_ wifiOnly: Bool) {
        self.wifiOnly = wifiOnly
        UserDefaults.standard.set(wifiOnly, forKey: Self.wifiOnlyKey)
        if wifiOnly && !isOnWiFi && isSyncing {
            syncTask?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            status = .waitingForWiFi
        } else if isEnabled && !userPaused && (!wifiOnly || isOnWiFi) {
            triggerSync()
        }
    }

    func setSyncVideos(_ enabled: Bool) {
        self.syncVideos = enabled
        UserDefaults.standard.set(enabled, forKey: Self.syncVideosKey)
        if isEnabled && !userPaused {
            if isSyncing {
                syncTask?.cancel()
            }
            scheduleDebouncedSync()
        }
    }

    func syncNow(model: GalleryModel) {
        self.model = model
        userPaused = false
        triggerSync()
    }

    func pause() {
        userPaused = true
        let remaining: Int
        if case .syncing(let done, let total) = status {
            remaining = max(0, total - done)
        } else {
            remaining = 0
        }
        syncTask?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        status = .paused(remaining: remaining)
    }

    func suspendForManualUpload() async {
        suspendedForManualUpload = true
        debounceTask?.cancel()
        debounceTask = nil

        guard let active = syncTask else { return }
        let remaining: Int
        if case .syncing(let done, let total) = status {
            remaining = max(0, total - done)
        } else {
            remaining = 0
        }
        active.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        await active.value
        if isEnabled && !userPaused {
            status = .paused(remaining: remaining)
        }
    }

    func resumeAfterManualUpload() {
        guard suspendedForManualUpload else { return }
        suspendedForManualUpload = false
        guard isEnabled, !userPaused else { return }
        scheduleDebouncedSync()
    }

    func backUpEntireLibrary(model: GalleryModel) async {
        self.model = model
        if !isEnabled {
            await setEnabled(true, model: model)
            guard isEnabled else { return }
        }
        await SyncedAssetsStore.shared.clearBaselineForFullBackup()
        await refreshCounts()
        userPaused = false
        triggerSync()
    }

    func resetSyncHistory() async {
        syncTask?.cancel()
        syncTask = nil
        UIApplication.shared.isIdleTimerDisabled = false
        await SyncedAssetsStore.shared.resetAll()
        await refreshCounts()
        if isEnabled {
            status = .upToDate
        }
    }

    // MARK: - Internals

    private func refreshCounts() async {
        let c = await SyncedAssetsStore.shared.counts()
        backedUpCount = c.synced
        existingLibraryCount = c.baselineSkipped
    }

    private func startNetworkMonitor() {
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) && !path.isExpensive && !path.isConstrained
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkUpdate(isOnWiFi: wifi, isOnline: online)
            }
        }
        monitor.start(queue: monitorQueue)
    }

    private func handleNetworkUpdate(isOnWiFi wifi: Bool, isOnline online: Bool) {
        let firstUpdate = !hasReceivedNetworkState
        let wasBlocked = firstUpdate || (wifiOnly && !isOnWiFi) || !isOnline
        hasReceivedNetworkState = true
        isOnWiFi = wifi
        isOnline = online

        guard isEnabled else { return }
        if !online || (wifiOnly && !wifi) {
            if isSyncing {
                syncTask?.cancel()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            if !userPaused {
                status = .waitingForWiFi
            }
        } else if wasBlocked && !userPaused {
            scheduleDebouncedSync()
        }
    }

    private func registerObserverIfNeeded() {
        guard observer == nil else { return }
        let bridge = PhotoLibraryObserverBridge { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedSync()
            }
        }
        observer = bridge
        PHPhotoLibrary.shared().register(bridge)
    }

    private func unregisterObserver() {
        if let observer {
            PHPhotoLibrary.shared().unregisterChangeObserver(observer)
            self.observer = nil
        }
    }

    private func scheduleDebouncedSync() {
        guard isEnabled, !userPaused, !suspendedForManualUpload else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.triggerSync()
        }
    }

    private func triggerSync() {
        guard isEnabled, let model, hasReceivedNetworkState, !suspendedForManualUpload else { return }
        if syncTask != nil { return }
        if model.isUploadingManually { return }

        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            status = .permissionDenied
            return
        }
        if !isOnline || (wifiOnly && !isOnWiFi) {
            status = .waitingForWiFi
            return
        }

        syncTask = Task { [weak self] in
            await self?.runSync(model: model)
        }
    }

    private func runSync(model: GalleryModel) async {
        guard await SyncCoordinator.shared.tryAcquire(owner: "foreground") else {
            return
        }
        defer {
            syncTask = nil
            activeVideoProgress = nil
            UIApplication.shared.isIdleTimerDisabled = false
            if isInBackground {
                endBackgroundGraceTask()
            }
            Task { await SyncCoordinator.shared.release(owner: "foreground") }
        }

        status = .scanning
        model.errorMessage = nil
        let includeVideos = self.syncVideos
        let allIDs = await Task.detached(priority: .userInitiated) {
            Self.fetchAllAssetIDs(includeVideos: includeVideos)
        }.value
        let pendingIDs = await SyncedAssetsStore.shared.filterUnsynced(allIDs)
        await refreshCounts()

        guard !pendingIDs.isEmpty else {
            status = .upToDate
            return
        }

        let total = pendingIDs.count
        var done = 0
        status = .syncing(done: 0, total: total)
        if total > 0 && !isInBackground {
            UIApplication.shared.isIdleTimerDisabled = true
        }

        let client = model.makeClient()
        let batcher = MealPassBatcher(client: client, maxBatchSize: 16)

        struct AssetUploadOutcome: Sendable {
            let localID: String
            let entry: CreateItemEntry
            let commits: [BlobCommit]
        }

        var pendingEntries: [CreateItemEntry] = []
        var pendingCommits: [BlobCommit] = []
        var pendingLocalIDs: [String] = []
        var hadError: String?

        let reportVideoProgress: @Sendable (String?) -> Void = { [weak self] text in
            Task { @MainActor in
                self?.activeVideoProgress = text
            }
        }

        await withTaskGroup(of: Result<AssetUploadOutcome, Error>?.self) { group in
            var nextIdx = 0
            let maxWorkers = 8

            func enqueueNext() {
                guard !Task.isCancelled, nextIdx < pendingIDs.count else { return }
                let localID = pendingIDs[nextIdx]
                nextIdx += 1
                group.addTask(priority: .utility) {
                    guard !Task.isCancelled else { return nil }
                    await ScrollActivityGate.shared.waitIfScrolling()
                    guard !Task.isCancelled else { return nil }
                    do {
                        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject else {
                            return nil
                        }
                        guard let (entry, commits) = try await Self.prepareAndUploadAsset(
                            asset: asset,
                            client: client,
                            batcher: batcher,
                            isBackground: false,
                            maxVideoBytes: nil,
                            cacheThumbInMemory: total <= 20,
                            cacheMediaOnDisk: true,
                            checkScrollGate: true,
                            onVideoProgress: reportVideoProgress
                        ) else {
                            return nil
                        }
                        return .success(AssetUploadOutcome(localID: localID, entry: entry, commits: commits))
                    } catch {
                        if FLDSMDFRClient.isCancellation(error) { return nil }
                        return .failure(error)
                    }
                }
            }

            for _ in 0..<min(maxWorkers, pendingIDs.count) { enqueueNext() }

            for await result in group {
                if !Task.isCancelled {
                    enqueueNext()
                }
                switch result {
                case .success(let out):
                    pendingEntries.append(out.entry)
                    pendingCommits.append(contentsOf: out.commits)
                    pendingLocalIDs.append(out.localID)
                    done += 1
                    status = .syncing(done: done, total: total)

                    let commitThreshold = (isInBackground || total <= 10) ? 1 : (total > 20 ? 12 : 4)
                    if out.entry.kind == "video" || pendingEntries.count >= commitThreshold {
                        let committed = await model.commitBatch(
                            entries: pendingEntries,
                            commits: pendingCommits,
                            client: client,
                            fromHistoricalSync: total > 20
                        )
                        if committed > 0 {
                            await SyncedAssetsStore.shared.markSynced(pendingLocalIDs)
                            await refreshCounts()
                        } else {
                            print("[Barely Sync] commitBatch returned 0 for \(pendingLocalIDs.count) item(s)")
                        }
                        pendingEntries.removeAll(keepingCapacity: true)
                        pendingCommits.removeAll(keepingCapacity: true)
                        pendingLocalIDs.removeAll(keepingCapacity: true)
                    }
                case .failure(let err):
                    if !(err is CancellationError) && (err as? URLError)?.code != .cancelled {
                        hadError = err.localizedDescription
                    }
                case nil:
                    break
                }
            }
        }

        if !pendingEntries.isEmpty {
            let finalEntries = pendingEntries
            let finalCommits = pendingCommits
            let finalIDs = pendingLocalIDs
            let isHistorical = total > 20
            await Task { @MainActor in
                let committed = await model.commitBatch(
                    entries: finalEntries,
                    commits: finalCommits,
                    client: client,
                    fromHistoricalSync: isHistorical
                )
                if committed > 0 {
                    await SyncedAssetsStore.shared.markSynced(finalIDs)
                    await self.refreshCounts()
                }
            }.value
        }
        await SyncedAssetsStore.shared.flush()
        await GeocodeCache.shared.flushNow()

        if Task.isCancelled {
            if !userPaused && (!isOnline || (wifiOnly && !isOnWiFi)) {
                status = .waitingForWiFi
            }
            return
        }

        model.health = try? await client.health()
        if let hadError {
            status = .error(hadError)
        } else {
            status = .upToDate
        }
    }

    private nonisolated static func fetchAllAssetIDs(includeVideos: Bool) -> [String] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if includeVideos {
            opts.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
        } else {
            opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        }
        let fetched = PHAsset.fetchAssets(with: opts)
        var ids: [String] = []
        ids.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            ids.append(asset.localIdentifier)
        }
        return ids
    }

    private struct LoadedAssetPayload: Sendable {
        let data: Data
        let filename: String?
        let utType: UTType?
        let creationDate: Date?
        let location: CLLocation?
    }

    private struct LoadedVideoPayload: Sendable {
        let fileURL: URL
        let filename: String?
        let utType: UTType?
        let creationDate: Date?
        let location: CLLocation?
    }

    private final class PhotoKitRequest<ID: Equatable & Sendable, Output: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var cancelled = false
        private var requestID: ID
        private var fileHandle: FileHandle?
        private var writeFailed = false
        private var continuation: CheckedContinuation<Output, Never>?
        private let cancelledOutput: Output
        private let cancelHandler: @Sendable (ID) -> Void

        init(
            initialID: ID,
            cancelledOutput: Output,
            fileHandle: FileHandle? = nil,
            cancelHandler: @escaping @Sendable (ID) -> Void
        ) {
            self.requestID = initialID
            self.cancelledOutput = cancelledOutput
            self.fileHandle = fileHandle
            self.cancelHandler = cancelHandler
        }

        func install(_ cont: CheckedContinuation<Output, Never>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled {
                try? fileHandle?.close()
                fileHandle = nil
                resumed = true
                return false
            }
            continuation = cont
            return true
        }

        func setRequestID(_ id: ID) {
            lock.lock()
            let shouldCancel = cancelled
            let prev = requestID
            requestID = id
            lock.unlock()
            if shouldCancel && id != prev {
                cancelHandler(id)
            }
        }

        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled, !resumed, !writeFailed, let fh = fileHandle else { return }
            do {
                try fh.write(contentsOf: chunk)
            } catch {
                writeFailed = true
            }
        }

        func finish(_ output: (_ writeOK: Bool) -> Output) {
            lock.lock()
            try? fileHandle?.close()
            fileHandle = nil
            guard !resumed, let cont = continuation else {
                lock.unlock()
                return
            }
            let val = output(!writeFailed && !cancelled)
            resumed = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: val)
        }

        func cancel() {
            lock.lock()
            cancelled = true
            try? fileHandle?.close()
            fileHandle = nil
            let id = requestID
            let cont = resumed ? nil : continuation
            resumed = true
            continuation = nil
            lock.unlock()
            cancelHandler(id)
            cont?.resume(returning: cancelledOutput)
        }
    }

    /// Streams the original video asset straight to a temporary file URL (0 RAM buffer).
    private nonisolated static func loadVideoPayload(asset: PHAsset, maxVideoBytes: Int64?) async -> LoadedVideoPayload? {
        guard !Task.isCancelled else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .fullSizeVideo })
            ?? resources.first(where: { $0.type == .video }) else {
            return nil
        }

        if let maxVideoBytes,
           let sizeNum = resource.value(forKey: "fileSize") as? Int64,
           sizeNum > maxVideoBytes {
            return nil
        }

        let utType = UTType(resource.uniformTypeIdentifier)
        let ext = (resource.originalFilename as NSString).pathExtension.lowercased()
        let safeExt = !ext.isEmpty ? ext : (utType?.preferredFilenameExtension ?? "mov")
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("barely-video-sync-\(UUID().uuidString).\(safeExt)")

        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: tempURL) else {
            return nil
        }

        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true

        let req = PhotoKitRequest<PHAssetResourceDataRequestID, Bool>(
            initialID: PHInvalidAssetResourceDataRequestID,
            cancelledOutput: false,
            fileHandle: fh
        ) { id in
            if id != PHInvalidAssetResourceDataRequestID {
                PHAssetResourceManager.default().cancelDataRequest(id)
            }
        }
        let ok: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard req.install(cont) else {
                    cont.resume(returning: false)
                    return
                }
                let reqID = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: opts,
                    dataReceivedHandler: { chunk in req.append(chunk) },
                    completionHandler: { error in
                        if let error {
                            print("[Barely Video Load] \(resource.originalFilename) failed: \(error.localizedDescription)")
                        }
                        req.finish { writeOK in error == nil && writeOK }
                    }
                )
                req.setRequestID(reqID)
            }
        } onCancel: {
            req.cancel()
        }

        guard ok, !Task.isCancelled, FileManager.default.fileExists(atPath: tempURL.path) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
        return LoadedVideoPayload(
            fileURL: tempURL,
            filename: resource.originalFilename,
            utType: utType,
            creationDate: asset.creationDate,
            location: asset.location
        )
    }

    private nonisolated static func loadAssetPayload(asset: PHAsset) async -> LoadedAssetPayload? {
        guard !Task.isCancelled else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let filename = resources.first(where: { $0.type == .fullSizePhoto })?.originalFilename
            ?? resources.first(where: { $0.type == .photo })?.originalFilename
        let creationDate = asset.creationDate
        let location = asset.location

        let opts = PHImageRequestOptions()
        opts.version = .current
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        opts.isSynchronous = false

        let req = PhotoKitRequest<PHImageRequestID, (Data?, String?)>(
            initialID: PHInvalidImageRequestID,
            cancelledOutput: (nil, nil)
        ) { id in
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
        }
        let (data, uti): (Data?, String?) = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard req.install(cont) else {
                    cont.resume(returning: (nil, nil))
                    return
                }
                let reqID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) { data, dataUTI, _, _ in
                    req.finish { _ in (data, dataUTI) }
                }
                req.setRequestID(reqID)
            }
        } onCancel: {
            req.cancel()
        }
        guard !Task.isCancelled, let data, !data.isEmpty else { return nil }
        return LoadedAssetPayload(
            data: data,
            filename: filename,
            utType: uti.flatMap { UTType($0) },
            creationDate: creationDate,
            location: location
        )
    }

    private nonisolated static func prepareAndUploadAsset(
        asset: PHAsset,
        client: FLDSMDFRClient,
        batcher: MealPassBatcher,
        isBackground: Bool,
        maxVideoBytes: Int64?,
        cacheThumbInMemory: Bool,
        cacheMediaOnDisk: Bool,
        checkScrollGate: Bool,
        isStopped: (@Sendable () -> Bool)? = nil,
        onVideoProgress: (@Sendable (String?) -> Void)? = nil
    ) async throws -> (CreateItemEntry, [BlobCommit])? {
        let stopped: @Sendable () -> Bool = { Task.isCancelled || (isStopped?() ?? false) }

        if asset.mediaType == .video {
            let runVideo: @Sendable () async throws -> (CreateItemEntry, [BlobCommit])? = {
                if checkScrollGate { await ScrollActivityGate.shared.waitIfScrolling() }
                guard !stopped() else { return nil }
                let tLoad = Date()
                let loadAndPrep: @Sendable () async throws -> (LoadedVideoPayload, PreparedVideo, Double, Double)? = {
                    guard let payload = await Self.loadVideoPayload(asset: asset, maxVideoBytes: maxVideoBytes) else {
                        return nil
                    }
                    let loadDone = Date().timeIntervalSince(tLoad)
                    if checkScrollGate { await ScrollActivityGate.shared.waitIfScrolling() }
                    guard !stopped() else {
                        try? FileManager.default.removeItem(at: payload.fileURL)
                        return nil
                    }
                    let tPrep = Date()
                    do {
                        let prep = try await MediaPrep.prepareVideo(
                            fileURL: payload.fileURL,
                            suggestedFilename: payload.filename,
                            contentType: payload.utType,
                            fallbackDate: payload.creationDate,
                            fallbackLocation: payload.location
                        )
                        return (payload, prep, loadDone, Date().timeIntervalSince(tPrep))
                    } catch {
                        try? FileManager.default.removeItem(at: payload.fileURL)
                        throw error
                    }
                }
                let result = isBackground
                    ? try await loadAndPrep()
                    : try await DecodeLimiter.videoPrep.withAsyncPermit(loadAndPrep)
                guard let (videoPayload, prepared, loadSec, prepSec) = result else { return nil }
                defer { try? FileManager.default.removeItem(at: videoPayload.fileURL) }

                await BlobCache.shared.store(
                    data: prepared.thumbData,
                    for: prepared.thumbSHA256,
                    cacheInMemory: cacheThumbInMemory
                )

                let uploadWork: @Sendable () async throws -> (CreateItemEntry, [BlobCommit]) = {
                    guard !isBackground else {
                        return try await client.uploadPreparedVideo(prepared, batcher: batcher)
                    }
                    let tUp = Date()
                    let mb = Double(prepared.sizeBytes) / 1e6
                    onVideoProgress?("video 0% (0 B / \(formatBytes(prepared.sizeBytes)))")
                    defer { onVideoProgress?(nil) }
                    do {
                        let uploaded = try await client.uploadPreparedVideo(
                            prepared,
                            batcher: batcher,
                            onProgress: { sent, totalBytes in
                                let pct = totalBytes > 0 ? Int((Double(sent) / Double(totalBytes) * 100).rounded()) : 0
                                onVideoProgress?("video \(pct)% (\(formatBytes(sent)) / \(formatBytes(totalBytes)))")
                            }
                        )
                        let upSec = max(0.01, Date().timeIntervalSince(tUp))
                        print(String(format: "[Barely Video Sync] %@ (%.1f MB) — load %.1fs, prep %.1fs, upload %.1fs (%.2f MB/s)", prepared.filename, mb, loadSec, prepSec, upSec, mb / upSec))
                        return uploaded
                    } catch {
                        let upSec = Date().timeIntervalSince(tUp)
                        print(String(format: "[Barely Video Sync] FAILED %@ (%.1f MB) after %.1fs: %@", prepared.filename, mb, upSec, error.localizedDescription))
                        throw error
                    }
                }
                let (entry, commits) = isBackground
                    ? try await uploadWork()
                    : try await DecodeLimiter.videoUpload.withAsyncPermit(uploadWork)

                if cacheMediaOnDisk {
                    await BlobCache.shared.storeVideoIfEligible(
                        from: prepared.fileURL,
                        sha256: prepared.originalSHA256,
                        ext: prepared.fileExtension,
                        sizeBytes: prepared.sizeBytes,
                        sortDate: videoPayload.creationDate
                    )
                }
                return (entry, commits)
            }

            return isBackground
                ? try await DecodeLimiter.videoBackground.withAsyncPermit(runVideo)
                : try await DecodeLimiter.videoForeground.withAsyncPermit(runVideo)
        }

        guard let photoPayload = await Self.loadAssetPayload(asset: asset) else {
            return nil
        }
        if checkScrollGate { await ScrollActivityGate.shared.waitIfScrolling() }
        guard !stopped() else { return nil }

        let prepared = try await MediaPrep.prepare(
            data: photoPayload.data,
            suggestedFilename: photoPayload.filename,
            contentType: photoPayload.utType,
            fallbackDate: photoPayload.creationDate,
            fallbackLocation: photoPayload.location,
            isBackground: isBackground
        )
        await BlobCache.shared.store(
            data: prepared.thumbData,
            for: prepared.thumbSHA256,
            cacheInMemory: cacheThumbInMemory
        )
        if cacheMediaOnDisk {
            await BlobCache.shared.storeOriginalIfEligible(
                data: prepared.originalData,
                for: prepared.originalSHA256,
                sortDate: photoPayload.creationDate
            )
            if let downData = prepared.downsampledData, let downSHA = prepared.downsampledSHA256 {
                await BlobCache.shared.storeOriginalIfEligible(
                    data: downData,
                    for: downSHA,
                    sortDate: photoPayload.creationDate
                )
            }
        }
        return try await client.uploadPreparedBlobs(prepared, batcher: batcher)
    }

    enum BgSyncOutcome: Sendable {
        case disabled
        case permissionDenied
        case busy
        case waitingForWiFi
        case upToDate
        case completed(uploaded: Int, hasMore: Bool, error: String?)
    }

    nonisolated static func runBackgroundSync(
        maxPhotos: Int,
        commitBatchSize: Int,
        maxVideoBytes: Int64? = nil
    ) async -> BgSyncOutcome {
        let enabled = UserDefaults.standard.bool(forKey: enabledKey)
        guard enabled else { return .disabled }

        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else { return .permissionDenied }

        guard await SyncCoordinator.shared.tryAcquire(owner: "background") else {
            return .busy
        }
        defer {
            Task { await SyncCoordinator.shared.release(owner: "background") }
        }

        let wifiOnly = (UserDefaults.standard.object(forKey: wifiOnlyKey) == nil)
            ? true
            : UserDefaults.standard.bool(forKey: wifiOnlyKey)
        let includeVideos = (UserDefaults.standard.object(forKey: syncVideosKey) == nil)
            ? true
            : UserDefaults.standard.bool(forKey: syncVideosKey)
        let netOK = await checkNetworkForBackground(wifiOnly: wifiOnly)
        guard netOK else { return .waitingForWiFi }

        let allIDs = fetchAllAssetIDs(includeVideos: includeVideos)
        let unsynced = await SyncedAssetsStore.shared.filterUnsynced(allIDs)
        guard !unsynced.isEmpty else { return .upToDate }

        let slice = Array(unsynced.prefix(maxPhotos))
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: slice, options: nil)
        var assetByID: [String: PHAsset] = [:]
        assetByID.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            assetByID[asset.localIdentifier] = asset
        }
        let orderedAssets: [(String, PHAsset)] = slice.compactMap { id in
            assetByID[id].map { (id, $0) }
        }
        guard !orderedAssets.isEmpty else { return .upToDate }

        let bgMonitor = NWPathMonitor()
        let bgMonitorQueue = DispatchQueue(label: "com.cloudy.barely.bgnet.live")
        let netDropped = AtomicFlag()
        bgMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied && (!wifiOnly || (path.usesInterfaceType(.wifi) && !path.isExpensive && !path.isConstrained))
            if !ok { netDropped.set() }
        }
        bgMonitor.start(queue: bgMonitorQueue)
        defer { bgMonitor.cancel() }

        let client = FLDSMDFRClient()
        let batcher = MealPassBatcher(client: client, maxBatchSize: 6)

        struct BgItem: Sendable {
            let localID: String
            let entry: CreateItemEntry
            let commits: [BlobCommit]
        }

        var pendingEntries: [CreateItemEntry] = []
        var pendingCommits: [BlobCommit] = []
        var pendingLocalIDs: [String] = []
        var totalCommitted = 0
        var firstError: String?

        func flushPending() async {
            guard !pendingEntries.isEmpty else { return }
            let entries = pendingEntries
            let commits = pendingCommits
            let ids = pendingLocalIDs
            pendingEntries.removeAll(keepingCapacity: true)
            pendingCommits.removeAll(keepingCapacity: true)
            pendingLocalIDs.removeAll(keepingCapacity: true)

            let commitResult: Result<Int, Error> = await Task.detached(priority: .utility) {
                do {
                    let resp = try await client.createItemsBatch(
                        BatchCreateItemsRequest(items: entries, blobs: commits)
                    )
                    return .success(resp.items.count)
                } catch {
                    return .failure(error)
                }
            }.value

            switch commitResult {
            case .success(let count) where count > 0:
                totalCommitted += count
                await SyncedAssetsStore.shared.markSynced(ids)
            case .failure(let err):
                if firstError == nil { firstError = err.localizedDescription }
            default:
                break
            }
        }

        await withTaskGroup(of: Result<BgItem, Error>?.self) { group in
            var nextIdx = 0
            let maxWorkers = 3

            func enqueueNext() {
                guard !Task.isCancelled, !netDropped.isSet(), nextIdx < orderedAssets.count else { return }
                let (localID, asset) = orderedAssets[nextIdx]
                nextIdx += 1
                group.addTask(priority: .background) {
                    guard !Task.isCancelled, !netDropped.isSet() else { return nil }
                    do {
                        guard let (entry, commits) = try await Self.prepareAndUploadAsset(
                            asset: asset,
                            client: client,
                            batcher: batcher,
                            isBackground: true,
                            maxVideoBytes: maxVideoBytes,
                            cacheThumbInMemory: false,
                            cacheMediaOnDisk: false,
                            checkScrollGate: false,
                            isStopped: { netDropped.isSet() }
                        ) else {
                            return nil
                        }
                        return .success(BgItem(localID: localID, entry: entry, commits: commits))
                    } catch {
                        if FLDSMDFRClient.isCancellation(error) { return nil }
                        return .failure(error)
                    }
                }
            }

            for _ in 0..<min(maxWorkers, orderedAssets.count) { enqueueNext() }

            for await result in group {
                if !Task.isCancelled && !netDropped.isSet() { enqueueNext() }
                switch result {
                case .success(let item):
                    pendingEntries.append(item.entry)
                    pendingCommits.append(contentsOf: item.commits)
                    pendingLocalIDs.append(item.localID)
                    if item.entry.kind == "video" || pendingEntries.count >= commitBatchSize {
                        await flushPending()
                    }
                case .failure(let err):
                    if firstError == nil { firstError = err.localizedDescription }
                case nil:
                    break
                }
            }
        }

        await flushPending()
        await SyncedAssetsStore.shared.flush()
        await GeocodeCache.shared.flushNow()
        let remaining = max(0, unsynced.count - totalCommitted)
        return .completed(uploaded: totalCommitted, hasMore: remaining > 0, error: firstError)
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        func isSet() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        func trySet() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !value else { return false }
            value = true
            return true
        }
    }

    private nonisolated static func checkNetworkForBackground(wifiOnly: Bool) async -> Bool {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.cloudy.barely.bgnet")
        let once = AtomicFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                monitor.pathUpdateHandler = { path in
                    guard once.trySet() else { return }
                    monitor.cancel()
                    let online = path.status == .satisfied
                    let wifiOK = path.usesInterfaceType(.wifi) && !path.isExpensive && !path.isConstrained
                    cont.resume(returning: online && (!wifiOnly || wifiOK))
                }
                monitor.start(queue: queue)
            }
        } onCancel: {
            monitor.cancel()
        }
    }
}

/// Schedules and handles iOS BGProcessingTask (idle/overnight bulk backup)
/// and BGAppRefreshTask (opportunistic daytime Wi-Fi backup).
enum BackgroundSyncScheduler {
    static let processingID = "com.cloudy.barely.sync"
    static let refreshID = "com.cloudy.barely.refresh"

    private static let lastSummaryKey = "barely_bg_last_summary_v1"
    private static let pendingRefreshKey = "barely_bg_pending_fg_refresh_v1"

    static func lastRunSummary() -> String? {
        UserDefaults.standard.string(forKey: lastSummaryKey)
    }

    static func consumePendingForegroundRefresh() -> Bool {
        let pending = UserDefaults.standard.bool(forKey: pendingRefreshKey)
        if pending {
            UserDefaults.standard.set(false, forKey: pendingRefreshKey)
        }
        return pending
    }

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processingID, using: nil) { task in
            guard let bgTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(task: bgTask, maxPhotos: 500, commitBatchSize: 6, maxVideoBytes: nil)
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: nil) { task in
            guard let bgTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(task: bgTask, maxPhotos: 15, commitBatchSize: 1, maxVideoBytes: 35_000_000)
        }
    }

    static func scheduleIfEnabled(hasMoreHint: Bool = true) {
        guard UserDefaults.standard.bool(forKey: "autoSyncEnabled") else {
            cancelAll()
            return
        }

        var submitError: String?

        let processing = BGProcessingTaskRequest(identifier: processingID)
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = false
        processing.earliestBeginDate = Date(timeIntervalSinceNow: hasMoreHint ? 2 * 60 : 30 * 60)
        do {
            try BGTaskScheduler.shared.submit(processing)
        } catch {
            submitError = describeSubmitError(error)
        }

        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: hasMoreHint ? 10 * 60 : 30 * 60)
        do {
            try BGTaskScheduler.shared.submit(refresh)
        } catch {
            if submitError == nil { submitError = describeSubmitError(error) }
        }

        if let submitError {
            UserDefaults.standard.set("Background schedule error: \(submitError)", forKey: lastSummaryKey)
        } else if UserDefaults.standard.string(forKey: lastSummaryKey) == nil {
            UserDefaults.standard.set("Background scheduled · Runs when iOS wakes app", forKey: lastSummaryKey)
        }
    }

    static func cancelAll() {
        BGTaskScheduler.shared.cancelAllTaskRequests()
    }

    private static func describeSubmitError(_ error: Error) -> String? {
        let ns = error as NSError
        if ns.domain == BGTaskScheduler.errorDomain {
            switch BGTaskScheduler.Error.Code(rawValue: ns.code) {
            case .unavailable:
                return "Background App Refresh disabled in iOS Settings"
            case .notPermitted:
                return "Task ID not permitted in Info.plist"
            case .tooManyPendingTaskRequests:
                return nil
            default:
                break
            }
        }
        return error.localizedDescription
    }

    private static func recordRun(_ outcome: CameraRollSyncManager.BgSyncOutcome) {
        let time = Date.now.formatted(date: .omitted, time: .shortened)
        let msg: String
        switch outcome {
        case .disabled:
            msg = "Last bg (\(time)): Disabled"
        case .permissionDenied:
            msg = "Last bg (\(time)): Photos access denied"
        case .busy:
            msg = "Last bg (\(time)): Foreground sync active"
        case .waitingForWiFi:
            msg = "Last bg (\(time)): Waiting for Wi-Fi"
        case .upToDate:
            msg = "Last bg (\(time)): Up to date"
        case .completed(let uploaded, _, let err):
            if uploaded > 0 {
                UserDefaults.standard.set(true, forKey: pendingRefreshKey)
                msg = "Last bg (\(time)): +\(uploaded) item\(uploaded == 1 ? "" : "s")"
            } else if let err {
                msg = "Last bg (\(time)): \(err)"
            } else {
                msg = "Last bg (\(time)): Up to date"
            }
        }
        UserDefaults.standard.set(msg, forKey: lastSummaryKey)
    }

    private final class BGTaskBox: @unchecked Sendable {
        let task: BGTask
        private let lock = NSLock()
        private var completed = false

        init(_ task: BGTask) { self.task = task }

        func finish(success: Bool) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            lock.unlock()
            task.setTaskCompleted(success: success)
        }
    }

    private static func handle(task: BGTask, maxPhotos: Int, commitBatchSize: Int, maxVideoBytes: Int64?) {
        let box = BGTaskBox(task)
        let work = Task {
            let outcome = await CameraRollSyncManager.runBackgroundSync(
                maxPhotos: maxPhotos,
                commitBatchSize: commitBatchSize,
                maxVideoBytes: maxVideoBytes
            )
            recordRun(outcome)

            let succeeded: Bool
            let hasMore: Bool
            switch outcome {
            case .upToDate, .disabled, .busy:
                succeeded = true
                hasMore = false
            case .waitingForWiFi:
                succeeded = true
                hasMore = true
            case .permissionDenied:
                succeeded = false
                hasMore = false
            case .completed(let uploaded, let more, let err):
                succeeded = (err == nil || uploaded > 0)
                hasMore = more
            }
            scheduleIfEnabled(hasMoreHint: hasMore)
            box.finish(success: succeeded)
        }

        task.expirationHandler = {
            work.cancel()
            scheduleIfEnabled(hasMoreHint: true)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                box.finish(success: false)
            }
        }
    }
}
