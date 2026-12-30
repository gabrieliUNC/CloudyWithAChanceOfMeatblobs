import AVFoundation
import LinkPresentation
import Photos
import SwiftUI
import UIKit

// MARK: - Viewer Main Controller


// MARK: - Apple-Photos-Style Hero Host + O(1) UIPageViewController

@MainActor
private final class PhotoViewerHostController: UIViewController {
    let backdropView: UIView = {
        let v = UIView()
        v.backgroundColor = .black
        v.alpha = 0
        return v
    }()

    let pager: UIPageViewController = {
        let p = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        p.view.backgroundColor = .clear
        return p
    }()

    private let heroView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.isHidden = true
        return iv
    }()

    private let gridBridge: GridTransitionBridge
    private let sourceRect: CGRect?
    private let sourceCornerRadius: CGFloat
    private let sourceImage: UIImage?
    var onDismissDragProgressUI: ((CGFloat) -> Void)?
    var onDismissComplete: (() -> Void)?

    private var hasStartedOpenAnimation = false
    private var isDismissing = false

    init(
        gridBridge: GridTransitionBridge,
        sourceRect: CGRect?,
        sourceCornerRadius: CGFloat,
        sourceImage: UIImage?
    ) {
        self.gridBridge = gridBridge
        self.sourceRect = sourceRect
        self.sourceCornerRadius = sourceCornerRadius
        self.sourceImage = sourceImage
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pager.view.isHidden = true
        view.addSubview(pager.view)
        pager.didMove(toParent: self)

        view.addSubview(heroView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        startOpenAnimationIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startOpenAnimationIfNeeded()
    }

    private func startOpenAnimationIfNeeded() {
        guard !hasStartedOpenAnimation,
              view.bounds.width > 0, view.bounds.height > 0,
              view.window != nil else { return }
        hasStartedOpenAnimation = true

        if let sourceRect, let img = sourceImage, img.size.width > 0, img.size.height > 0 {
            let startFrame = view.convert(sourceRect, from: nil)
            let endFrame = Self.aspectFitRect(for: img.size, in: view.bounds)

            heroView.transform = .identity
            heroView.image = img
            heroView.frame = startFrame
            heroView.layer.cornerRadius = sourceCornerRadius
            heroView.alpha = 1
            heroView.isHidden = false
            backdropView.alpha = 0
            pager.view.isHidden = true

            UIView.animate(
                withDuration: 0.32,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.25,
                options: [.allowUserInteraction]
            ) {
                self.heroView.frame = endFrame
                self.heroView.layer.cornerRadius = 0
                self.backdropView.alpha = 1.0
            } completion: { _ in
                guard !self.isDismissing else { return }
                self.pager.view.isHidden = false
                self.heroView.isHidden = true
                (self.pager.viewControllers?.first as? VideoPageViewController)?.ensurePlaybackStartedIfActive()
            }
        } else {
            pager.view.isHidden = false
            (pager.viewControllers?.first as? VideoPageViewController)?.ensurePlaybackStartedIfActive()
            UIView.animate(withDuration: 0.20) {
                self.backdropView.alpha = 1.0
            }
        }
    }

    func handleDragBegan(itemID: String) {
        gridBridge.setHiddenItemID(itemID)
        // Silently ensure the target tile is positioned in the hidden grid behind the black backdrop.
        _ = gridBridge.frameInWindow(forItemID: itemID, scrollIfNeeded: true)
    }

    func handleDragProgress(_ progress: CGFloat) {
        backdropView.alpha = max(0, 1.0 - progress * 1.15)
        onDismissDragProgressUI?(progress)
    }

    func handleDragCancelled() {
        UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.3) {
            self.backdropView.alpha = 1.0
        }
        onDismissDragProgressUI?(0)
    }

    func performHeroDismiss(from pageVC: any MediaPageViewController, velocityY: CGFloat) {
        guard !isDismissing else { return }
        isDismissing = true
        onDismissDragProgressUI?(1.0)

        let itemID = pageVC.item.id
        gridBridge.setHiddenItemID(itemID)
        let dest = gridBridge.frameInWindow(forItemID: itemID, scrollIfNeeded: true)
        let img = pageVC.displayedImage
            ?? (pageVC.item.isVideo ? nil : BlobCache.shared.memoryOriginalImage(for: pageVC.item.viewerSHA))
            ?? BlobCache.shared.bestMemoryImage(for: pageVC.item.displaySHA)

        if let dest, let img {
            let startFrame = pageVC.currentImageFrame(in: view)
            let endFrame = view.convert(dest.rect, from: nil)

            heroView.transform = .identity
            heroView.image = img
            heroView.frame = startFrame
            heroView.layer.cornerRadius = 0
            heroView.alpha = 1
            heroView.isHidden = false
            pager.view.isHidden = true

            let springVel = min(1.2, max(0.2, velocityY / 1000.0))
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: springVel,
                options: [.curveEaseOut]
            ) {
                self.heroView.frame = endFrame
                self.heroView.layer.cornerRadius = dest.cornerRadius
                self.backdropView.alpha = 0
            } completion: { _ in
                self.onDismissComplete?()
            }
        } else {
            UIView.animate(withDuration: 0.20, delay: 0, options: [.curveEaseOut]) {
                self.pager.view.alpha = 0
                self.backdropView.alpha = 0
            } completion: { _ in
                self.onDismissComplete?()
            }
        }
    }

    private static func aspectFitRect(for imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, imageSize.width > 0, imageSize.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let x = max((bounds.width - fitted.width) * 0.5, 0)
        let y = max((bounds.height - fitted.height) * 0.5, 0)
        return CGRect(origin: CGPoint(x: x, y: y), size: fitted)
    }
}

private struct PhotoPagerView: UIViewControllerRepresentable {
    let model: GalleryModel
    let initialItem: CloudItem
    let currentID: String
    let gridBridge: GridTransitionBridge
    let sourceRect: CGRect?
    let sourceCornerRadius: CGFloat
    let sourceImage: UIImage?
    let onPageChanged: (String) -> Void
    let onSingleTap: () -> Void
    let onSwipeUpInfo: () -> Void
    let onDismissDragProgress: (CGFloat) -> Void
    let onDismissComplete: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PhotoViewerHostController {
        let host = PhotoViewerHostController(
            gridBridge: gridBridge,
            sourceRect: sourceRect,
            sourceCornerRadius: sourceCornerRadius,
            sourceImage: sourceImage
        )
        host.onDismissDragProgressUI = { [weak coord = context.coordinator] p in
            coord?.parent.onDismissDragProgress(p)
        }
        host.onDismissComplete = { [weak coord = context.coordinator] in
            coord?.parent.onDismissComplete()
        }
        context.coordinator.host = host
        host.pager.dataSource = context.coordinator
        host.pager.delegate = context.coordinator

        if let initialVC = context.coordinator.makePage(forID: currentID) {
            host.pager.setViewControllers([initialVC], direction: .forward, animated: false)
        }
        return host
    }

    func updateUIViewController(_ host: PhotoViewerHostController, context: Context) {
        context.coordinator.parent = self
        let visibleID = (host.pager.viewControllers?.first as? any MediaPageViewController)?.item.id
        if visibleID != currentID, let targetVC = context.coordinator.makePage(forID: currentID) {
            host.pager.setViewControllers([targetVC], direction: .forward, animated: false)
            gridBridge.setHiddenItemID(currentID)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PhotoPagerView
        weak var host: PhotoViewerHostController?

        init(parent: PhotoPagerView) {
            self.parent = parent
        }

        func makePage(forID id: String) -> (any MediaPageViewController)? {
            guard let item = itemForID(id) else { return nil }
            let callbacks = ViewerPageCallbacks(
                makeClient: { [model = parent.model] in model.makeClient() },
                onSingleTap: { [weak self] in self?.parent.onSingleTap() },
                onSwipeUpInfo: { [weak self] in self?.parent.onSwipeUpInfo() },
                onDismissDragBegan: { [weak self] id in self?.host?.handleDragBegan(itemID: id) },
                onDismissDragProgress: { [weak self] p in self?.host?.handleDragProgress(p) },
                onDismissDragCancelled: { [weak self] in self?.host?.handleDragCancelled() },
                onRequestHeroDismiss: { [weak self] vc, velY in
                    self?.host?.performHeroDismiss(from: vc, velocityY: velY)
                }
            )
            return item.isVideo
                ? VideoPageViewController(item: item, callbacks: callbacks)
                : PhotoPageViewController(item: item, callbacks: callbacks)
        }

        private func itemForID(_ id: String) -> CloudItem? {
            parent.model.item(forID: id)
                ?? parent.model.items.first(where: { $0.id == id })
                ?? (parent.initialItem.id == id ? parent.initialItem : nil)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let cur = viewController as? any MediaPageViewController,
                  let idx = parent.model.itemIndexByID[cur.item.id],
                  idx > 0 else { return nil }
            return makePage(forID: parent.model.items[idx - 1].id)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let cur = viewController as? any MediaPageViewController,
                  let idx = parent.model.itemIndexByID[cur.item.id],
                  idx + 1 < parent.model.items.count else { return nil }
            return makePage(forID: parent.model.items[idx + 1].id)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let cur = pageViewController.viewControllers?.first as? any MediaPageViewController else { return }
            parent.gridBridge.setHiddenItemID(cur.item.id)
            parent.onPageChanged(cur.item.id)
        }
    }
}

// MARK: - Fullscreen Paging Photo Viewer

struct ViewerView: View {
    let model: GalleryModel
    let initialItem: CloudItem
    let gridBridge: GridTransitionBridge
    let sourceRect: CGRect?
    let sourceCornerRadius: CGFloat
    let sourceImage: UIImage?
    let onDismissComplete: () -> Void

    @State private var currentID: String
    @State private var showChrome = false
    @State private var showInfo = false
    @State private var showDeleteConfirm = false
    @State private var showInfoDeleteConfirm = false
    @State private var isPreparingShare = false
    @State private var isSaving = false
    @State private var dismissDragProgress: CGFloat = 0
    @State private var statusBanner: String?
    @State private var lastPrefetchIndex: Int?

    init(
        item: CloudItem,
        model: GalleryModel,
        gridBridge: GridTransitionBridge,
        sourceRect: CGRect?,
        sourceCornerRadius: CGFloat,
        sourceImage: UIImage?,
        onDismissComplete: @escaping () -> Void
    ) {
        self.model = model
        self.initialItem = item
        self.gridBridge = gridBridge
        self.sourceRect = sourceRect
        self.sourceCornerRadius = sourceCornerRadius
        self.sourceImage = sourceImage
        self.onDismissComplete = onDismissComplete
        _currentID = State(initialValue: item.id)
    }

    private var currentItem: CloudItem? {
        model.item(forID: currentID)
            ?? model.items.first(where: { $0.id == currentID })
            ?? (initialItem.id == currentID ? initialItem : nil)
    }

    var body: some View {
        ZStack {
            PhotoPagerView(
                model: model,
                initialItem: initialItem,
                currentID: currentID,
                gridBridge: gridBridge,
                sourceRect: sourceRect,
                sourceCornerRadius: sourceCornerRadius,
                sourceImage: sourceImage,
                onPageChanged: { newID in
                    currentID = newID
                    if let item = currentItem {
                        Task { await model.loadMoreIfNeeded(current: item) }
                    }
                },
                onSingleTap: {
                    withAnimation(.easeInOut(duration: 0.18)) { showChrome.toggle() }
                },
                onSwipeUpInfo: {
                    showInfo = true
                },
                onDismissDragProgress: { progress in
                    dismissDragProgress = progress
                },
                onDismissComplete: {
                    onDismissComplete()
                }
            )
            .ignoresSafeArea()

            if showChrome, let item = currentItem {
                VStack {
                    topBar(for: item)
                    Spacer()
                }
                .opacity(max(0, 1.0 - Double(dismissDragProgress) * 2.5))
                .transition(.opacity)
            }

            if let statusBanner {
                VStack {
                    Spacer()
                    Text(statusBanner)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(GlacierTheme.rim, lineWidth: 0.8))
                        .padding(.bottom, 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome && dismissDragProgress < 0.05)
        .task(id: currentID) {
            await prefetchRowAndNeighbors(around: currentID)
        }
        .sheet(isPresented: $showInfo) {
            if let item = currentItem {
                infoSheet(for: item)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.clear)
                    .modifier(DeleteConfirmModifier(item: item, isPresented: $showInfoDeleteConfirm) {
                        performDelete(item)
                    })
            }
        }
        .modifier(DeleteConfirmModifier(item: currentItem, isPresented: $showDeleteConfirm) {
            if let item = currentItem {
                performDelete(item)
            }
        })
    }

    /// Pipelined ±10 neighbor prefetch:
    /// - Photos: warms disk-cached ±1/±2 into RAM immediately and batch-fetches uncached ±10 into the 1 GB originals cache.
    /// - Videos: never pollutes the photo originals cache; pre-resolves ±2 DownloadOrders and pre-caches ±1 clips <= 40 MB into `videos/`.
    private func prefetchRowAndNeighbors(around id: String) async {
        guard let cur = model.itemIndexByID[id], cur < model.items.count else { return }
        let client = model.makeClient()
        let activeItem = model.items[cur]
        let forwardFirst = lastPrefetchIndex.map { cur >= $0 } ?? true
        lastPrefetchIndex = cur

        let radius = 10
        var photoNeighborSHAs: [String] = []
        photoNeighborSHAs.reserveCapacity(radius * 2)
        var immediatePhotoDecodeSHAs = Set<String>()
        var nearbyVideos: [(sha256: String, ext: String, sizeBytes: Int64, preloadDisk: Bool)] = []

        for dist in 1...radius {
            let candidates = forwardFirst ? [cur + dist, cur - dist] : [cur - dist, cur + dist]
            for candidateIdx in candidates {
                guard candidateIdx >= 0, candidateIdx < model.items.count else { continue }
                let neighbor = model.items[candidateIdx]
                if neighbor.isVideo {
                    if dist <= 2 {
                        nearbyVideos.append((
                            sha256: neighbor.blobSHA256,
                            ext: neighbor.fileExtension,
                            sizeBytes: neighbor.sizeBytes,
                            preloadDisk: dist == 1
                        ))
                    }
                } else {
                    photoNeighborSHAs.append(neighbor.viewerSHA)
                    if dist <= 2 { immediatePhotoDecodeSHAs.insert(neighbor.viewerSHA) }
                }
            }
        }

        // 1) Warm already-cached ±1/±2 photo neighbors from disk into RAM immediately.
        let diskWarmTask = Task {
            for sha in photoNeighborSHAs where immediatePhotoDecodeSHAs.contains(sha) {
                guard !Task.isCancelled else { return }
                await BlobCache.shared.warmOriginalFromDiskIfPresent(sha256: sha)
            }
        }

        // 2) Prioritize active media first:
        //    - Photo: fetch active viewer image (downsampled_sha256 when available) before neighbor batch.
        //    - Remote (uncached) video: give AVPlayer a 600 ms uncontested head-start for moov + first GOP.
        if !activeItem.isVideo {
            _ = try? await BlobCache.shared.fetchImage(sha256: activeItem.viewerSHA, client: client)
        } else if BlobCache.shared.cachedVideoFileURL(sha256: activeItem.blobSHA256, ext: activeItem.fileExtension) == nil {
            try? await Task.sleep(for: .milliseconds(600))
        }
        await diskWarmTask.value
        guard !Task.isCancelled else { return }

        // 3) Batch-prefetch surrounding photos + pre-warm nearby videos in parallel.
        async let photoPrefetch: Void = {
            guard !photoNeighborSHAs.isEmpty else { return }
            await BlobCache.shared.prefetchOriginalsBatch(
                sha256s: photoNeighborSHAs,
                decodeToRAM: immediatePhotoDecodeSHAs,
                client: client
            )
        }()
        async let videoPrefetch: Void = {
            guard !nearbyVideos.isEmpty else { return }
            await BlobCache.shared.prefetchNearbyVideos(entries: nearbyVideos, client: client)
        }()
        _ = await (photoPrefetch, videoPrefetch)
    }

    private func performDelete(_ item: CloudItem) {
        guard let idx = model.itemIndexByID[item.id], idx < model.items.count else { return }
        let nextID: String? = if model.items.count > 1 {
            idx + 1 < model.items.count ? model.items[idx + 1].id : model.items[idx - 1].id
        } else {
            nil
        }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showInfo = false

        if let nextID {
            currentID = nextID
        }
        guard let removedIdx = model.removeLocal(item) else { return }
        let isLastPhoto = (nextID == nil)
        if isLastPhoto {
            onDismissComplete()
        }

        Task {
            do {
                try await model.confirmDelete(item, restoreAt: removedIdx)
            } catch {
                if isLastPhoto {
                    model.errorMessage = "Delete failed: \(error.localizedDescription)"
                } else {
                    flashBanner("Delete failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func topBar(for item: CloudItem) -> some View {
        let location = item.parsedMetadata?.location?.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let location, !location.isEmpty {
                    Text(location)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(formattedTimestamp(for: item))
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.78))
                } else {
                    Text(formattedTimestamp(for: item))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            .shadow(color: .black.opacity(0.65), radius: 6, y: 1)

            Spacer()

            HStack(spacing: 2) {
                Button { showInfo = true } label: {
                    Image(systemName: "info.circle")
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                }
                Button { showDeleteConfirm = true } label: {
                    Image(systemName: "trash")
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.55), .black.opacity(0.20), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private func infoSheet(for item: CloudItem) -> some View {
        let meta = item.parsedMetadata
        return ZStack {
            GlacierTheme.sheetGradient
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitleText(for: item, meta: meta))
                        .font(.footnote)
                        .foregroundStyle(GlacierTheme.iceMist)
                }

                HStack(spacing: 8) {
                    if let camera = meta?.camera {
                        Label(camera, systemImage: "camera")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .glacierCard(cornerRadius: 10)
                    }
                    if let location = meta?.location, !location.isEmpty {
                        Label(location, systemImage: "mappin.and.ellipse")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .glacierCard(cornerRadius: 10)
                    }
                }

                HStack(spacing: 12) {
                    Image(systemName: "cloud.fill")
                        .font(.title3)
                        .foregroundStyle(GlacierTheme.cyanEnd)
                        .frame(width: 38, height: 38)
                        .background(GlacierTheme.cyanStart.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("sellBourne · Google Drive")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("SHA-256  \(item.blobSHA256.prefix(8))...\(item.blobSHA256.suffix(5))")
                            .font(.caption.monospaced())
                            .foregroundStyle(GlacierTheme.iceMist)
                    }
                    Spacer()
                }
                .padding(14)
                .glacierCard(cornerRadius: 16)
                .onTapGesture {
                    UIPasteboard.general.string = item.blobSHA256
                    flashBanner("Copied SHA-256")
                }

                Spacer()

                HStack(spacing: 10) {
                    Button { Task { await prepareShare(for: item) } } label: {
                        HStack(spacing: 6) {
                            if isPreparingShare {
                                ProgressView().tint(.white).scaleEffect(0.8)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                            Text("Share")
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .glacierCard(cornerRadius: 22)
                    }
                    .disabled(isPreparingShare)

                    Button { Task { await saveToPhotoLibrary(for: item) } } label: {
                        HStack(spacing: 6) {
                            if isSaving {
                                ProgressView().tint(GlacierTheme.darkInk).scaleEffect(0.8)
                            } else {
                                Image(systemName: "arrow.down.to.line")
                            }
                            Text(isSaving ? "Saving..." : "Save to Device")
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(GlacierTheme.darkInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(GlacierTheme.cyanGradient, in: Capsule())
                    }
                    .disabled(isSaving)

                    Button {
                        showInfoDeleteConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 44)
                            .glacierCard(cornerRadius: 22)
                    }
                }
            }
            .padding(20)
        }
    }

    private func resolvedFileURL(for item: CloudItem) async throws -> URL? {
        if item.isVideo {
            if let cached = BlobCache.shared.cachedVideoFileURL(sha256: item.blobSHA256, ext: item.fileExtension) {
                return cached
            }
            return try await BlobCache.shared.fetchVideoFileURL(
                sha256: item.blobSHA256,
                ext: item.fileExtension,
                sizeBytes: item.sizeBytes,
                client: model.makeClient()
            )
        }
        // Zero-hop synchronous disk hit: avoids BlobCache actor queue + directory scan for the active photo.
        if let hit = BlobCache.shared.cachedOriginalFileURL(sha256: item.blobSHA256) {
            return hit
        }
        let batch = try await BlobCache.shared.fetchOriginalFileURLsBatch(
            sha256s: [item.blobSHA256],
            client: model.makeClient()
        )
        return batch[item.blobSHA256]
    }

    private func prepareShare(for item: CloudItem) async {
        guard !isPreparingShare else { return }
        isPreparingShare = true
        defer { isPreparingShare = false }

        do {
            let thumb = BlobCache.shared.bestMemoryImage(for: item.displaySHA)
            if let fileURL = try await resolvedFileURL(for: item) {
                try await SharePresenter.presentFiles(entries: [
                    ShareFileEntry(filename: item.name, sourceURL: fileURL, thumbnail: thumb)
                ])
            } else {
                let data = try await BlobCache.shared.fetchData(sha256: item.blobSHA256, client: model.makeClient())
                try await SharePresenter.present(entries: [
                    ShareEntry(filename: item.name, data: data, thumbnail: thumb)
                ])
            }
        } catch {
            flashBanner("Share failed: \(error.localizedDescription)")
        }
    }

    private func saveToPhotoLibrary(for item: CloudItem) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else {
            flashBanner("Photo library permission denied")
            return
        }
        do {
            var createdLocalID: String?
            let fileURL = try await resolvedFileURL(for: item)
            let resourceType: PHAssetResourceType = item.isVideo ? .video : .photo

            if let fileURL {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    let opts = PHAssetResourceCreationOptions()
                    opts.originalFilename = item.name
                    opts.shouldMoveFile = false
                    req.addResource(with: resourceType, fileURL: fileURL, options: opts)
                    createdLocalID = req.placeholderForCreatedAsset?.localIdentifier
                }
            } else {
                let data = try await BlobCache.shared.fetchData(sha256: item.blobSHA256, client: model.makeClient())
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, data: data, options: nil)
                    createdLocalID = req.placeholderForCreatedAsset?.localIdentifier
                }
            }

            showInfo = false
            flashBanner("Saved to Photos")

            // Record saved ID off-path so UI finishes instantly while preventing Camera Roll Auto-Sync duplicates.
            if let createdLocalID {
                Task.detached(priority: .utility) {
                    await SyncedAssetsStore.shared.markSynced([createdLocalID])
                }
            }
        } catch {
            flashBanner("Save failed: \(error.localizedDescription)")
        }
    }

    private func flashBanner(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(for: .seconds(2))
            if statusBanner == text { statusBanner = nil }
        }
    }

    private func formattedTimestamp(for item: CloudItem) -> String {
        let date = model.itemDates[item.id] ?? item.parsedDate
        guard date != .distantPast else { return item.name }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())) · \(date.formatted(date: .omitted, time: .shortened))"
    }

    private func subtitleText(for item: CloudItem, meta: CloudItem.Metadata?) -> String {
        var parts: [String] = []
        if item.isVideo, let dur = meta?.duration, dur > 0 {
            parts.append(CloudItem.formatDuration(dur))
        }
        if let w = meta?.width, let h = meta?.height, w > 0, h > 0 {
            parts.append("\(w) × \(h)")
        }
        if item.isVideo, let fps = meta?.fps, fps > 0 {
            parts.append("\(Int(fps.rounded())) fps")
        }
        parts.append(formatBytes(item.sizeBytes))
        let fmt = item.mimeType
            .replacingOccurrences(of: "image/", with: "")
            .replacingOccurrences(of: "video/", with: "")
            .replacingOccurrences(of: "quicktime", with: "MOV")
            .uppercased()
        parts.append(fmt)
        return parts.joined(separator: " · ")
    }
}

private struct DeleteConfirmModifier: ViewModifier {
    let item: CloudItem?
    @Binding var isPresented: Bool
    let onConfirm: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete this \(item?.isVideo == true ? "video" : "photo") from Barely?",
            isPresented: $isPresented,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive, action: onConfirm)
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct ShareEntry: Sendable {
    let filename: String
    let data: Data
    let thumbnail: UIImage?
}

struct ShareFileEntry: Sendable {
    let filename: String
    let sourceURL: URL
    let thumbnail: UIImage?
}

/// Instant native share sheet presented directly on the topmost UIKit VC (zero nested SwiftUI sheet stall),
/// hard-linking cached disk files with ~0 RAM overhead and supplying pre-decoded thumbnails via LPLinkMetadata.
@MainActor
enum SharePresenter {
    static func presentFiles(entries: [ShareFileEntry]) async throws {
        guard !entries.isEmpty else { return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barely-share-\(UUID().uuidString)", isDirectory: true)

        let includeThumbs = entries.count <= 4
        let prepared: [(URL, String, UIImage?)] = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var out: [(URL, String, UIImage?)] = []
            var usedNames: Set<String> = []

            for (idx, entry) in entries.enumerated() {
                let safe = uniqueFilename(entry.filename, idx: idx, used: &usedNames)
                let dst = dir.appendingPathComponent(safe)
                // Hard-link on APFS (0 bytes copied, 0 RAM); fall back to file copy if cross-volume.
                do {
                    try FileManager.default.linkItem(at: entry.sourceURL, to: dst)
                } catch {
                    try FileManager.default.copyItem(at: entry.sourceURL, to: dst)
                }
                out.append((dst, safe, includeThumbs ? entry.thumbnail : nil))
            }
            return out
        }.value

        presentActivity(items: prepared, cleanupDir: dir)
    }

    static func present(entries: [ShareEntry]) async throws {
        guard !entries.isEmpty else { return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barely-share-\(UUID().uuidString)", isDirectory: true)

        let written: [(URL, String, UIImage?)] = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var out: [(URL, String, UIImage?)] = []
            var usedNames: Set<String> = []

            for (idx, entry) in entries.enumerated() {
                let safe = uniqueFilename(entry.filename, idx: idx, used: &usedNames)
                let url = dir.appendingPathComponent(safe)
                try entry.data.write(to: url, options: .atomic)
                out.append((url, safe, entry.thumbnail))
            }
            return out
        }.value

        presentActivity(items: written, cleanupDir: dir)
    }

    private nonisolated static func uniqueFilename(_ raw: String, idx: Int, used: inout Set<String>) -> String {
        var safe = raw.replacingOccurrences(of: "/", with: "_")
        if safe.isEmpty { safe = "photo_\(idx + 1).heic" }
        if !used.insert(safe).inserted {
            let ns = safe as NSString
            let ext = ns.pathExtension
            let stem = ns.deletingPathExtension
            safe = ext.isEmpty ? "\(stem)_\(idx + 1)" : "\(stem)_\(idx + 1).\(ext)"
        }
        return safe
    }

    private static func presentActivity(items: [(URL, String, UIImage?)], cleanupDir: URL) {
        let sources = items.map { ShareItemSource(url: $0.0, title: $0.1, thumbnail: $0.2) }
        let activityVC = UIActivityViewController(activityItems: sources, applicationActivities: nil)
        activityVC.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: cleanupDir)
        }

        guard let topVC = topViewController() else {
            try? FileManager.default.removeItem(at: cleanupDir)
            return
        }
        if let pop = activityVC.popoverPresentationController {
            pop.sourceView = topVC.view
            pop.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.maxY - 60, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        topVC.present(activityVC, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

private final class ShareItemSource: NSObject, UIActivityItemSource {
    let url: URL
    let title: String
    let thumbnail: UIImage?

    init(url: URL, title: String, thumbnail: UIImage?) {
        self.url = url
        self.title = title
        self.thumbnail = thumbnail
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        url
    }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        url
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let meta = LPLinkMetadata()
        meta.title = title
        if let thumbnail {
            meta.imageProvider = NSItemProvider(object: thumbnail)
        }
        return meta
    }
}
