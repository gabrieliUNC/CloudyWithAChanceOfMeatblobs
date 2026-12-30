import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@Observable
@MainActor
final class DateRangeBannerState {
    var text: String?
}

@Observable
@MainActor
final class PullRefreshState {
    var pullDistance: CGFloat = 0
    var isRefreshing = false
}

struct TimelineView: View {
    private enum ActiveSheet: Identifiable {
        case add
        case settings
        var id: Int { self == .add ? 0 : 1 }
    }

    private struct HeroLaunchContext {
        let item: CloudItem
        let sourceRect: CGRect?
        let cornerRadius: CGFloat
        let sourceImage: UIImage?
    }

    private struct DragSelectState {
        var isActive = false
        var anchorID: String?
        var adding = true
        var preDragSelectedIDs: Set<String> = []
        var lastHoverID: String?
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var model = GalleryModel()
    @AppStorage("gridColumns") private var columnCount = 3
    @State private var pullState = PullRefreshState()
    @State private var activeSheet: ActiveSheet?
    @State private var heroLaunch: HeroLaunchContext?
    @State private var gridBridge = GridTransitionBridge()
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var showBatchDeleteConfirm = false
    @State private var isSharingBatch = false
    @State private var dragSelect = DragSelectState()
    @State private var dateRangeBanner = DateRangeBannerState()

    private let refreshTrigger: CGFloat = 72

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            GlacierBackground()

            VStack(spacing: 0) {
                headerBar
                DateRangeSubheaderView(bannerState: dateRangeBanner, model: model)

                if let err = model.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                        Spacer()
                        Button("Settings") { activeSheet = .settings }
                            .font(.caption.bold())
                            .foregroundStyle(GlacierTheme.cyanEnd)
                    }
                    .padding(12)
                    .glacierCard(cornerRadius: 14)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                if model.items.isEmpty && !model.isLoading {
                    ScrollView { emptyState }
                } else {
                    ZStack(alignment: .top) {
                        PhotoGridCollectionView(
                            model: model,
                            gridBridge: gridBridge,
                            dataRevision: model.dataRevision,
                            cacheEpoch: model.cacheEpoch,
                            columnCount: columnCount,
                            isSelecting: isSelecting,
                            selectedIDs: selectedIDs,
                            isPullRefreshing: pullState.isRefreshing,
                            hasMorePages: model.nextCursor != nil,
                            refreshTrigger: refreshTrigger,
                            onTapItem: { item in handleTap(item) },
                            onDragSelectBegan: { id in beginDragSelect(itemID: id) },
                            onDragSelectChanged: { id in updateDragSelect(itemID: id) },
                            onDragSelectEnded: { endDragSelect() },
                            onColumnCountChanged: { cols in columnCount = cols },
                            onVisibleBoundaryIDsChanged: { firstID, lastID in
                                updateDateRange(firstID: firstID, lastID: lastID)
                            },
                            onNearEnd: {
                                Task { await model.loadMore() }
                            },
                            onPullDistanceChanged: { dist in
                                if dist > 0 || pullState.pullDistance != 0 {
                                    pullState.pullDistance = dist
                                }
                            },
                            onTriggerRefresh: { triggerPullRefresh() }
                        )

                        PullRefreshOverlayView(state: pullState, trigger: refreshTrigger)
                    }
                    .clipped()
                }
            }

            if isSelecting {
                selectionActionBar
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let banner = model.uploadBanner {
                uploadToast(banner)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let opened = heroLaunch {
                ViewerView(
                    item: opened.item,
                    model: model,
                    gridBridge: gridBridge,
                    sourceRect: opened.sourceRect,
                    sourceCornerRadius: opened.cornerRadius,
                    sourceImage: opened.sourceImage,
                    onDismissComplete: {
                        gridBridge.setHiddenItemID(nil)
                        heroLaunch = nil
                    }
                )
                .zIndex(100)
            }
        }
        .task {
            Haptics.prepareAll()
            updateDateRange(firstID: nil, lastID: nil)
            await model.refresh()
            updateDateRange(firstID: nil, lastID: nil)
            await model.sync.bootstrap(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.sync.onForeground(model: model)
            } else if phase == .background {
                model.sync.onBackground()
            }
        }
        .sheet(item: $activeSheet) { sheet in
            PlusSheetView(model: model, openSettingsImmediately: sheet == .settings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.clear)
            }
        .confirmationDialog(
            "Delete \(selectedIDs.count) item\(selectedIDs.count == 1 ? "" : "s") from Barely?",
            isPresented: $showBatchDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete \(selectedIDs.count)", role: .destructive) {
                performBatchDelete()
            }
            Button("Cancel", role: .cancel) {}
        }
        .animation(.snappy(duration: 0.25), value: model.uploadBanner)
        .animation(.snappy(duration: 0.22), value: isSelecting)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            if isSelecting {
                Text(selectedIDs.isEmpty ? "Select Items" : "\(selectedIDs.count) Selected")
                    .font(.title3.bold())
                    .foregroundStyle(.white)

                Spacer()

                Button {
                    Haptics.tap.impactOccurred()
                    if selectedIDs.count == model.items.count {
                        selectedIDs.removeAll()
                    } else {
                        selectedIDs = Set(model.items.map(\.id))
                    }
                } label: {
                    Text(selectedIDs.count == model.items.count ? "Clear" : "Select All")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(GlacierTheme.cyanEnd)
                        .glacierPill()
                }

                Button {
                    Haptics.tap.impactOccurred()
                    exitSelectMode()
                } label: {
                    Text("Cancel")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .glacierPill(fillOpacity: 0.14)
                }
            } else {
                Button {
                    Haptics.tap.impactOccurred()
                    activeSheet = .add
                } label: {
                    HStack(spacing: 10) {
                        Image("GlacierLogo")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(GlacierTheme.rim, lineWidth: 0.8)
                            )

                        Text("Barely")
                            .font(.system(size: 26, weight: .bold, design: .default))
                            .foregroundStyle(.white)

                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(GlacierTheme.iceMist.opacity(0.85))
                            .padding(.top, 2)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                SyncStatusPill(
                    sync: model.sync,
                    isConnected: model.isConnected,
                    isLoading: model.isLoading
                ) {
                    activeSheet = .settings
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, model.items.isEmpty ? 12 : 4)
    }

    private func triggerPullRefresh() {
        guard !pullState.isRefreshing else { return }
        Haptics.notch.impactOccurred()
        pullState.isRefreshing = true
        Task {
            await model.refresh()
            try? await Task.sleep(for: .milliseconds(320))
            withAnimation(.snappy(duration: 0.26)) {
                pullState.isRefreshing = false
                pullState.pullDistance = 0
            }
        }
    }

    private func handleTap(_ item: CloudItem) {
        guard !dragSelect.isActive else { return }
        if isSelecting {
            Haptics.selectTick.impactOccurred(intensity: 0.9)
            Haptics.selectTick.prepare()
            if selectedIDs.contains(item.id) {
                selectedIDs.remove(item.id)
                if selectedIDs.isEmpty { exitSelectMode() }
            } else {
                selectedIDs.insert(item.id)
            }
        } else {
            guard heroLaunch == nil else { return }
            Haptics.tap.impactOccurred()
            Haptics.tap.prepare()
            let source = gridBridge.frameInWindow(forItemID: item.id, scrollIfNeeded: false)
            let img = gridBridge.currentImage(forItemID: item.id)
                ?? BlobCache.shared.memoryOriginalImage(for: item.viewerSHA)
                ?? BlobCache.shared.memoryOriginalImage(for: item.blobSHA256)
                ?? BlobCache.shared.bestMemoryImage(for: item.displaySHA)
            gridBridge.setHiddenItemID(item.id)
            heroLaunch = HeroLaunchContext(
                item: item,
                sourceRect: source?.rect,
                cornerRadius: source?.cornerRadius ?? (columnCount == 1 ? 12 : 0),
                sourceImage: img
            )
        }
    }

    private func updateDateRange(firstID: String?, lastID: String?) {
        let next = computeDateRangeText(firstID: firstID, lastID: lastID)
        if next != dateRangeBanner.text {
            dateRangeBanner.text = next
        }
    }

    private func computeDateRangeText(firstID: String?, lastID: String?) -> String? {
        guard !model.items.isEmpty else { return nil }
        var d1: Date?
        var d2: Date?

        if let firstID, let date = model.itemDates[firstID], date != .distantPast {
            d1 = date
        }
        if let lastID, let date = model.itemDates[lastID], date != .distantPast {
            d2 = date
        }
        if d1 == nil && d2 == nil {
            for item in model.items.prefix(30) {
                if let d = model.itemDates[item.id], d != .distantPast {
                    if d1 == nil || d > d1! { d1 = d }
                    if d2 == nil || d < d2! { d2 = d }
                }
            }
        }
        let earliest = [d1, d2].compactMap { $0 }.min()
        let latest = [d1, d2].compactMap { $0 }.max()
        guard let earliest, let latest else { return nil }

        let cal = Calendar.current
        if cal.isDate(earliest, inSameDayAs: latest) {
            return latest.formatted(.dateTime.month(.abbreviated).day().year())
        }
        let eComps = cal.dateComponents([.year, .month], from: earliest)
        let lComps = cal.dateComponents([.year, .month], from: latest)
        if eComps.year == lComps.year && eComps.month == lComps.month {
            let day = cal.component(.day, from: latest)
            let year = cal.component(.year, from: latest)
            return "\(earliest.formatted(.dateTime.month(.abbreviated).day())) – \(day), \(year)"
        }
        if eComps.year == lComps.year {
            return "\(earliest.formatted(.dateTime.month(.abbreviated).day())) – \(latest.formatted(.dateTime.month(.abbreviated).day().year()))"
        }
        return "\(earliest.formatted(.dateTime.month(.abbreviated).year())) – \(latest.formatted(.dateTime.month(.abbreviated).year()))"
    }

    private func beginDragSelect(itemID startID: String) -> Bool {
        guard model.itemIndexByID[startID] != nil else { return false }

        let adding = !selectedIDs.contains(startID)
        dragSelect = DragSelectState(
            isActive: true,
            anchorID: startID,
            adding: adding,
            preDragSelectedIDs: selectedIDs,
            lastHoverID: startID
        )
        isSelecting = true
        if adding {
            selectedIDs.insert(startID)
        } else {
            selectedIDs.remove(startID)
        }
        Haptics.selectStart.impactOccurred(intensity: 1.0)
        Haptics.selectStart.prepare()
        Haptics.selectTick.prepare()
        return true
    }

    private func updateDragSelect(itemID hoverID: String) {
        guard dragSelect.isActive,
              let anchorID = dragSelect.anchorID,
              hoverID != dragSelect.lastHoverID,
              let anchorIdx = model.itemIndexByID[anchorID],
              let hoverIdx = model.itemIndexByID[hoverID] else { return }

        let low = min(anchorIdx, hoverIdx)
        let high = max(anchorIdx, hoverIdx)
        guard low >= 0, high < model.items.count else { return }

        dragSelect.lastHoverID = hoverID
        var updated = dragSelect.preDragSelectedIDs
        for idx in low...high {
            let id = model.items[idx].id
            if dragSelect.adding {
                updated.insert(id)
            } else {
                updated.remove(id)
            }
        }
        selectedIDs = updated
        Haptics.selectTick.impactOccurred(intensity: 0.85)
        Haptics.selectTick.prepare()
    }

    private func endDragSelect() {
        guard dragSelect.isActive else { return }
        dragSelect = DragSelectState()
        if selectedIDs.isEmpty {
            isSelecting = false
        }
    }

    private var selectionActionBar: some View {
        HStack(spacing: 14) {
            Button {
                let chosen = model.items.filter { selectedIDs.contains($0.id) }
                Task { await shareItems(chosen) }
            } label: {
                HStack(spacing: 7) {
                    if isSharingBatch {
                        ProgressView().tint(GlacierTheme.darkInk).scaleEffect(0.8)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Text(isSharingBatch ? "Preparing..." : "Share")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(GlacierTheme.darkInk)
                .padding(.horizontal, 22)
                .padding(.vertical, 11)
                .background(GlacierTheme.cyanGradient, in: Capsule())
            }
            .disabled(selectedIDs.isEmpty || isSharingBatch)
            .opacity(selectedIDs.isEmpty ? 0.45 : 1.0)

            Button {
                showBatchDeleteConfirm = true
            } label: {
                Label("Delete", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .background(Color.red.opacity(0.75), in: Capsule())
            }
            .disabled(selectedIDs.isEmpty || isSharingBatch)
            .opacity(selectedIDs.isEmpty ? 0.45 : 1.0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(GlacierTheme.rim, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
    }

    private func exitSelectMode() {
        isSelecting = false
        selectedIDs.removeAll()
        dragSelect.preDragSelectedIDs.removeAll(keepingCapacity: false)
    }

    private func performBatchDelete() {
        let idsToDelete = selectedIDs
        guard !idsToDelete.isEmpty else { return }
        Haptics.notch.impactOccurred()
        exitSelectMode()

        let removed = model.removeLocalBatch(ids: idsToDelete)
        Task {
            do {
                try await model.confirmDeleteBatch(removed)
            } catch {
                model.errorMessage = "Delete failed: \(error.localizedDescription)"
            }
        }
    }

    private func shareItems(_ chosen: [CloudItem]) async {
        guard !chosen.isEmpty else { return }
        isSharingBatch = true
        defer { isSharingBatch = false }

        do {
            let client = model.makeClient()
            let photoItems = chosen.filter { !$0.isVideo }
            let videoItems = chosen.filter { $0.isVideo }

            async let photoURLsTask: [String: URL] = {
                guard !photoItems.isEmpty else { return [:] }
                return try await BlobCache.shared.fetchOriginalFileURLsBatch(
                    sha256s: photoItems.map(\.blobSHA256),
                    client: client
                )
            }()

            async let videoURLsTask: [String: URL] = {
                guard !videoItems.isEmpty else { return [:] }
                var out: [String: URL] = [:]
                try await withThrowingTaskGroup(of: (String, URL).self) { group in
                    var next = 0
                    func enqueue() {
                        guard next < videoItems.count else { return }
                        let vid = videoItems[next]
                        next += 1
                        group.addTask(priority: .userInitiated) {
                            if let local = BlobCache.shared.cachedVideoFileURL(sha256: vid.blobSHA256, ext: vid.fileExtension) {
                                return (vid.blobSHA256, local)
                            }
                            let url = try await BlobCache.shared.fetchVideoFileURL(
                                sha256: vid.blobSHA256,
                                ext: vid.fileExtension,
                                sizeBytes: vid.sizeBytes,
                                client: client
                            )
                            return (vid.blobSHA256, url)
                        }
                    }
                    for _ in 0..<min(3, videoItems.count) { enqueue() }
                    for try await (sha, url) in group {
                        out[sha] = url
                        enqueue()
                    }
                }
                return out
            }()

            let (photoURLs, videoURLs) = try await (photoURLsTask, videoURLsTask)
            var urlBySHA = photoURLs
            for (k, v) in videoURLs { urlBySHA[k] = v }

            let entries: [ShareFileEntry] = chosen.compactMap { item in
                guard let url = urlBySHA[item.blobSHA256] else { return nil }
                return ShareFileEntry(
                    filename: item.name,
                    sourceURL: url,
                    thumbnail: BlobCache.shared.bestMemoryImage(for: item.displaySHA)
                )
            }
            guard !entries.isEmpty else { return }
            try await SharePresenter.presentFiles(entries: entries)
            exitSelectMode()
        } catch {
            model.errorMessage = "Share failed: \(error.localizedDescription)"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image("GlacierLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .opacity(0.85)
            Text("Your glacier is clear")
                .font(.title3.bold())
                .foregroundStyle(.white)
            Text("Tap Barely above to upload photos and videos directly to your 5 TB Google Drive.")
                .font(.subheadline)
                .foregroundStyle(GlacierTheme.iceMist)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 110)
    }

    private func uploadToast(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().tint(GlacierTheme.cyanEnd).scaleEffect(0.8)
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(GlacierTheme.rim, lineWidth: 1))
    }
}

// MARK: - Native UIKit Photo Grid (True Cell Recycling + Bidirectional Prefetching)

private struct PhotoGridCollectionView: UIViewRepresentable {
    let model: GalleryModel
    let gridBridge: GridTransitionBridge
    let dataRevision: Int
    let cacheEpoch: Int
    let columnCount: Int
    let isSelecting: Bool
    let selectedIDs: Set<String>
    let isPullRefreshing: Bool
    let hasMorePages: Bool
    let refreshTrigger: CGFloat
    let onTapItem: (CloudItem) -> Void
    let onDragSelectBegan: (String) -> Bool
    let onDragSelectChanged: (String) -> Void
    let onDragSelectEnded: () -> Void
    let onColumnCountChanged: (Int) -> Void
    let onVisibleBoundaryIDsChanged: (String?, String?) -> Void
    let onNearEnd: () -> Void
    let onPullDistanceChanged: (CGFloat) -> Void
    let onTriggerRefresh: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UICollectionView {
        let cv = UICollectionView(frame: .zero, collectionViewLayout: Self.makeLayout(columns: columnCount))
        cv.backgroundColor = .clear
        cv.alwaysBounceVertical = true
        cv.showsVerticalScrollIndicator = true
        cv.indicatorStyle = .white
        cv.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 28, right: 0)
        cv.delegate = context.coordinator
        cv.prefetchDataSource = context.coordinator

        cv.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuseID)
        cv.register(
            MonthHeaderReusableView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: MonthHeaderReusableView.reuseID
        )

        context.coordinator.attach(collectionView: cv)
        context.coordinator.applySnapshot(revision: dataRevision, force: true)
        return cv
    }

    func updateUIView(_ uiView: UICollectionView, context: Context) {
        context.coordinator.sync(with: self, in: uiView)
    }

    static func dismantleUIView(_ uiView: UICollectionView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    static func makeLayout(columns: Int) -> UICollectionViewCompositionalLayout {
        let cols = min(max(columns, 1), 16)
        let spacing: CGFloat = cols == 1 ? 8 : (cols >= 7 ? 1 : 2)
        let hInset: CGFloat = cols == 1 ? 8 : (cols >= 7 ? 2 : 4)

        return UICollectionViewCompositionalLayout { _, env in
            let availW = max(1, env.container.effectiveContentSize.width - hInset * 2)
            let itemSide = max(1, (availW - spacing * CGFloat(cols - 1)) / CGFloat(cols))

            let itemSize = NSCollectionLayoutSize(
                widthDimension: .absolute(itemSide),
                heightDimension: .absolute(itemSide)
            )
            let item = NSCollectionLayoutItem(layoutSize: itemSize)

            let groupSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .absolute(itemSide)
            )
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: groupSize, repeatingSubitem: item, count: cols)
            group.interItemSpacing = .fixed(spacing)

            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: hInset, bottom: 12, trailing: hInset)

            let headerSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .absolute(42)
            )
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: headerSize,
                elementKind: UICollectionView.elementKindSectionHeader,
                alignment: .top
            )
            section.boundarySupplementaryItems = [header]
            return section
        }
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate {
        private var parent: PhotoGridCollectionView
        private weak var collectionView: UICollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<String, String>?

        private var sectionTitles: [String] = []
        private var lastRevision = -1
        private var lastCacheEpoch = -1
        private var currentColumns: Int
        private var lastIsSelecting: Bool
        private var lastSelectedIDs: Set<String>
        private var lastPullRefreshing = false
        private var lastReportedPull: CGFloat = 0
        private var armedRefresh = false

        private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]
        private var dateRangeTask: Task<Void, Never>?
        private var lastScrollActivityNotedAt: UInt64 = 0
        private var hiddenItemID: String?

        private var longPressRecognizer: UILongPressGestureRecognizer?
        private var pinchRecognizer: UIPinchGestureRecognizer?
        private var isDragSelecting = false
        private var isPinching = false
        private var pinchStartColumns = 3
        private var pinchAnchorID: String?
        private var pinchAnchorViewportY: CGFloat = 0
        nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

        init(parent: PhotoGridCollectionView) {
            self.parent = parent
            self.currentColumns = parent.columnCount
            self.lastCacheEpoch = parent.cacheEpoch
            self.lastIsSelecting = parent.isSelecting
            self.lastSelectedIDs = parent.selectedIDs
            self.lastPullRefreshing = parent.isPullRefreshing
            super.init()

            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.forceUnlockGestures()
                }
            }
        }

        deinit {
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
        }

        func teardown() {
            cancelAllPrefetches()
            dateRangeTask?.cancel()
            dateRangeTask = nil
            parent.gridBridge.frameLookup = nil
            parent.gridBridge.imageLookup = nil
            parent.gridBridge.hiddenIDHandler = nil
            forceUnlockGestures()
        }

        private func registerBridge() {
            parent.gridBridge.frameLookup = { [weak self] itemID, scrollIfNeeded in
                self?.frameInWindow(forItemID: itemID, scrollIfNeeded: scrollIfNeeded)
            }
            parent.gridBridge.imageLookup = { [weak self] itemID in
                self?.visibleImage(forItemID: itemID)
            }
            parent.gridBridge.hiddenIDHandler = { [weak self] itemID in
                self?.setHiddenItemID(itemID)
            }
        }

        private func frameInWindow(forItemID id: String, scrollIfNeeded: Bool) -> (rect: CGRect, cornerRadius: CGFloat)? {
            guard let cv = collectionView, let ds = dataSource, let ip = ds.indexPath(for: id) else {
                return nil
            }
            if scrollIfNeeded {
                let visibleRect = CGRect(origin: cv.contentOffset, size: cv.bounds.size)
                let attrs = cv.layoutAttributesForItem(at: ip)
                if attrs == nil || !visibleRect.intersects(attrs!.frame) {
                    cv.scrollToItem(at: ip, at: .centeredVertically, animated: false)
                    cv.layoutIfNeeded()
                }
            }
            let frameInCV: CGRect
            if let cell = cv.cellForItem(at: ip) {
                frameInCV = cell.frame
            } else if let attrs = cv.layoutAttributesForItem(at: ip) {
                frameInCV = attrs.frame
            } else {
                return nil
            }
            let windowRect = cv.convert(frameInCV, to: nil)
            let corner: CGFloat = currentColumns == 1 ? 12 : 0
            return (windowRect, corner)
        }

        private func visibleImage(forItemID id: String) -> UIImage? {
            guard let cv = collectionView,
                  let ip = dataSource?.indexPath(for: id),
                  let cell = cv.cellForItem(at: ip) as? PhotoGridCell else {
                return nil
            }
            return cell.currentImage
        }

        private func setHiddenItemID(_ newID: String?) {
            let oldID = hiddenItemID
            guard oldID != newID else { return }
            hiddenItemID = newID
            guard let cv = collectionView, let ds = dataSource else { return }
            if let oldID, let oldIP = ds.indexPath(for: oldID),
               let oldCell = cv.cellForItem(at: oldIP) as? PhotoGridCell {
                oldCell.setHeroHidden(false)
            }
            if let newID, let newIP = ds.indexPath(for: newID),
               let newCell = cv.cellForItem(at: newIP) as? PhotoGridCell {
                newCell.setHeroHidden(true)
            }
        }

        private func itemForID(_ id: String) -> CloudItem? {
            parent.model.item(forID: id)
        }

        func attach(collectionView cv: UICollectionView) {
            self.collectionView = cv
            registerBridge()

            let ds = UICollectionViewDiffableDataSource<String, String>(collectionView: cv) { [weak self] cv, indexPath, itemID in
                guard let cell = cv.dequeueReusableCell(withReuseIdentifier: PhotoGridCell.reuseID, for: indexPath) as? PhotoGridCell,
                      let self,
                      let item = self.itemForID(itemID) else {
                    return UICollectionViewCell()
                }
                let bucket = BlobCache.ThumbBucket.forColumns(self.currentColumns)
                cell.configure(
                    sha: item.displaySHA,
                    bucket: bucket,
                    durationLabel: self.parent.model.itemDurationLabels[item.id],
                    isPicked: self.parent.selectedIDs.contains(item.id),
                    isSelecting: self.parent.isSelecting,
                    columnCount: self.currentColumns,
                    clientProvider: { FLDSMDFRClient() }
                )
                cell.setHeroHidden(item.id == self.hiddenItemID)
                return cell
            }

            ds.supplementaryViewProvider = { [weak self] cv, kind, indexPath in
                guard kind == UICollectionView.elementKindSectionHeader,
                      let header = cv.dequeueReusableSupplementaryView(
                        ofKind: kind,
                        withReuseIdentifier: MonthHeaderReusableView.reuseID,
                        for: indexPath
                      ) as? MonthHeaderReusableView,
                      let self,
                      indexPath.section < self.sectionTitles.count else {
                    return UICollectionReusableView()
                }
                header.configure(title: self.sectionTitles[indexPath.section], compact: self.currentColumns == 1)
                return header
            }
            self.dataSource = ds

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.22
            longPress.allowableMovement = 12
            longPress.cancelsTouchesInView = true
            longPress.delegate = self
            cv.addGestureRecognizer(longPress)
            self.longPressRecognizer = longPress

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            cv.addGestureRecognizer(pinch)
            self.pinchRecognizer = pinch
        }

        func sync(with newParent: PhotoGridCollectionView, in cv: UICollectionView) {
            self.parent = newParent
            registerBridge()

            if newParent.dataRevision != lastRevision {
                applySnapshot(revision: newParent.dataRevision, force: false)
            }

            if newParent.cacheEpoch != lastCacheEpoch {
                lastCacheEpoch = newParent.cacheEpoch
                cancelAllPrefetches()
                if let ds = dataSource {
                    ds.applySnapshotUsingReloadData(ds.snapshot())
                }
            }

            if !isPinching && newParent.columnCount != currentColumns {
                let anchor = centerVisibleItemID(in: cv)
                let anchorY = anchor.flatMap { viewportCenterY(forItemID: $0, in: cv) } ?? (cv.bounds.height * 0.5)
                applyColumnCount(newParent.columnCount, in: cv, anchorID: anchor, desiredViewportY: anchorY)
            }

            if newParent.isSelecting != lastIsSelecting || newParent.selectedIDs != lastSelectedIDs {
                lastIsSelecting = newParent.isSelecting
                lastSelectedIDs = newParent.selectedIDs
                updateVisibleSelectionStates(in: cv, animated: true)
            }

            if newParent.isPullRefreshing != lastPullRefreshing {
                lastPullRefreshing = newParent.isPullRefreshing
                let targetTop: CGFloat = newParent.isPullRefreshing ? 72 : 0
                UIView.animate(withDuration: 0.26) {
                    cv.contentInset.top = targetTop
                }
            }
        }

        func applySnapshot(revision: Int, force: Bool) {
            guard force || revision != lastRevision, let dataSource else { return }
            lastRevision = revision

            let sections = parent.model.sections
            var titles: [String] = []
            titles.reserveCapacity(sections.count)
            var snapshot = NSDiffableDataSourceSnapshot<String, String>()
            for sec in sections where !sec.items.isEmpty {
                titles.append(sec.title)
                snapshot.appendSections([sec.title])
                snapshot.appendItems(sec.items.map(\.id), toSection: sec.title)
            }
            sectionTitles = titles
            dataSource.apply(snapshot, animatingDifferences: false)
            scheduleDateRangeUpdate()
        }

        private func viewportCenterY(forItemID id: String, in cv: UICollectionView) -> CGFloat? {
            guard let ip = dataSource?.indexPath(for: id),
                  let attrs = cv.layoutAttributesForItem(at: ip) else { return nil }
            return attrs.center.y - cv.contentOffset.y
        }

        private func applyColumnCount(
            _ target: Int,
            in cv: UICollectionView,
            anchorID: String?,
            desiredViewportY: CGFloat
        ) {
            let clamped = min(max(target, 1), 16)
            let oldCols = currentColumns
            let oldBucket = BlobCache.ThumbBucket.forColumns(oldCols)
            let newBucket = BlobCache.ThumbBucket.forColumns(clamped)
            currentColumns = clamped
            cancelAllPrefetches()

            cv.setCollectionViewLayout(PhotoGridCollectionView.makeLayout(columns: clamped), animated: false)
            cv.layoutIfNeeded()

            // Preserve the pinched photo's vertical viewport position smoothly instead of jumping to dead center.
            if let anchorID,
               let ip = dataSource?.indexPath(for: anchorID),
               let attrs = cv.layoutAttributesForItem(at: ip) {
                let minY = -cv.adjustedContentInset.top
                let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                let desiredOffset = attrs.center.y - desiredViewportY
                cv.setContentOffset(CGPoint(x: 0, y: min(max(desiredOffset, minY), maxY)), animated: false)
            }

            for ip in cv.indexPathsForVisibleItems {
                guard let cell = cv.cellForItem(at: ip) as? PhotoGridCell,
                      let itemID = dataSource?.itemIdentifier(for: ip),
                      let item = itemForID(itemID) else { continue }
                if oldBucket != newBucket {
                    cell.configure(
                        sha: item.displaySHA,
                        bucket: newBucket,
                        durationLabel: parent.model.itemDurationLabels[item.id],
                        isPicked: parent.selectedIDs.contains(item.id),
                        isSelecting: parent.isSelecting,
                        columnCount: clamped,
                        clientProvider: { FLDSMDFRClient() }
                    )
                } else {
                    cell.applyDurationBadge(
                        text: parent.model.itemDurationLabels[item.id],
                        columnCount: clamped
                    )
                    cell.applySelection(
                        isPicked: parent.selectedIDs.contains(item.id),
                        isSelecting: parent.isSelecting,
                        columnCount: clamped,
                        animated: false
                    )
                }
            }

            if (oldCols == 1) != (clamped == 1) {
                for case let header as MonthHeaderReusableView in cv.visibleSupplementaryViews(
                    ofKind: UICollectionView.elementKindSectionHeader
                ) {
                    header.setCompact(clamped == 1)
                }
            }
            scheduleDateRangeUpdate()
        }

        private func updateVisibleSelectionStates(in cv: UICollectionView, animated: Bool) {
            for ip in cv.indexPathsForVisibleItems {
                guard let cell = cv.cellForItem(at: ip) as? PhotoGridCell,
                      let itemID = dataSource?.itemIdentifier(for: ip) else { continue }
                cell.applySelection(
                    isPicked: parent.selectedIDs.contains(itemID),
                    isSelecting: parent.isSelecting,
                    columnCount: currentColumns,
                    animated: animated
                )
            }
        }

        private func centerVisibleItemID(in cv: UICollectionView) -> String? {
            let centerPt = CGPoint(x: cv.bounds.midX, y: cv.contentOffset.y + cv.bounds.midY)
            if let ip = cv.indexPathForItem(at: centerPt), let id = dataSource?.itemIdentifier(for: ip) {
                return id
            }
            let visible = cv.indexPathsForVisibleItems
            guard !visible.isEmpty else { return nil }
            let sorted = visible.sorted()
            return dataSource?.itemIdentifier(for: sorted[sorted.count / 2])
        }

        private func cancelAllPrefetches() {
            for task in prefetchTasks.values { task.cancel() }
            prefetchTasks.removeAll(keepingCapacity: true)
        }

        private func forceUnlockGestures() {
            if isDragSelecting {
                collectionView?.panGestureRecognizer.isEnabled = true
                isDragSelecting = false
                parent.onDragSelectEnded()
            }
            if isPinching {
                collectionView?.transform = .identity
                collectionView?.panGestureRecognizer.isEnabled = true
                isPinching = false
                pinchAnchorID = nil
            }
            ScrollActivityGate.shared.endScrollingSoon()
        }

        // MARK: - UICollectionViewDelegate

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard !isDragSelecting, !isPinching,
                  let itemID = dataSource?.itemIdentifier(for: indexPath),
                  let item = itemForID(itemID) else { return }
            parent.onTapItem(item)
        }

        // MARK: - UICollectionViewDataSourcePrefetching (Bidirectional Disk + Ahead-of-Scroll Network)

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            let bucket = BlobCache.ThumbBucket.forColumns(currentColumns)
            for ip in indexPaths {
                guard let itemID = dataSource?.itemIdentifier(for: ip),
                      let item = itemForID(itemID) else { continue }
                guard prefetchTasks[ip] == nil,
                      BlobCache.shared.memoryImage(for: item.displaySHA, bucket: bucket) == nil else { continue }
                let sha = item.displaySHA
                prefetchTasks[ip] = Task { [weak self] in
                    await BlobCache.shared.loadThumbnail(
                        sha256: sha,
                        bucket: bucket,
                        highPriority: false,
                        clientProvider: { FLDSMDFRClient() }
                    )
                    _ = self?.prefetchTasks.removeValue(forKey: ip)
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            for ip in indexPaths {
                prefetchTasks.removeValue(forKey: ip)?.cancel()
            }
        }

        // MARK: - UIScrollViewDelegate (Zero-Allocation Scroll Hot Path)

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            ScrollActivityGate.shared.noteScrollActivity()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                ScrollActivityGate.shared.endScrollingSoon()
                flushDateRangeNow()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            ScrollActivityGate.shared.endScrollingSoon()
            flushDateRangeNow()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // Throttle scroll-gate keep-alive to once per 120ms so sync stays paused throughout long decelerations.
            let now = DispatchTime.now().uptimeNanoseconds
            if now &- lastScrollActivityNotedAt > 120_000_000 {
                lastScrollActivityNotedAt = now
                ScrollActivityGate.shared.noteScrollActivity()
            }

            let pull = max(0, -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top))
            if pull != lastReportedPull {
                lastReportedPull = pull
                parent.onPullDistanceChanged(pull)
            }
            if pull >= parent.refreshTrigger && !armedRefresh && !parent.isPullRefreshing && !isDragSelecting && !isPinching {
                armedRefresh = true
                parent.onTriggerRefresh()
            } else if pull < 12 {
                armedRefresh = false
            }

            // O(1) zero-allocation pagination trigger (no ObjC IndexPath array bridging per frame!).
            if parent.hasMorePages, scrollView.contentSize.height > 0 {
                let remaining = scrollView.contentSize.height - (scrollView.contentOffset.y + scrollView.bounds.height)
                if remaining < scrollView.bounds.height * 2.5 {
                    parent.onNearEnd()
                }
            }

            scheduleDateRangeUpdate()
        }

        private func scheduleDateRangeUpdate() {
            guard dateRangeTask == nil else { return }
            dateRangeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard let self else { return }
                self.dateRangeTask = nil
                self.flushDateRangeNow()
            }
        }

        private func flushDateRangeNow() {
            guard let cv = collectionView, let dataSource else { return }
            let visible = cv.indexPathsForVisibleItems
            guard !visible.isEmpty else { return }
            // Single pass finds only min and max visible IndexPaths (2 lookups instead of 560).
            var minIP = visible[0]
            var maxIP = visible[0]
            for ip in visible.dropFirst() {
                if ip < minIP { minIP = ip }
                if ip > maxIP { maxIP = ip }
            }
            let firstID = dataSource.itemIdentifier(for: minIP)
            let lastID = dataSource.itemIdentifier(for: maxIP)
            parent.onVisibleBoundaryIDsChanged(firstID, lastID)
        }

        // MARK: - Gestures (O(1) Drag-Select & Zero-Haptic 1..16 Pinch Zoom)

        @objc private func handleLongPress(_ r: UILongPressGestureRecognizer) {
            guard let cv = collectionView, !isPinching else { return }
            let pt = r.location(in: cv)

            switch r.state {
            case .began:
                if let ip = cv.indexPathForItem(at: pt),
                   let itemID = dataSource?.itemIdentifier(for: ip),
                   parent.onDragSelectBegan(itemID) {
                    isDragSelecting = true
                    cv.panGestureRecognizer.isEnabled = false
                }
            case .changed:
                if isDragSelecting,
                   let ip = cv.indexPathForItem(at: pt),
                   let itemID = dataSource?.itemIdentifier(for: ip) {
                    parent.onDragSelectChanged(itemID)
                }
            case .ended, .cancelled, .failed:
                if isDragSelecting {
                    isDragSelecting = false
                    cv.panGestureRecognizer.isEnabled = true
                    parent.onDragSelectEnded()
                }
            default:
                break
            }
        }

        @objc private func handlePinch(_ r: UIPinchGestureRecognizer) {
            guard let cv = collectionView, !isDragSelecting else { return }

            switch r.state {
            case .began:
                isPinching = true
                pinchStartColumns = currentColumns
                let pt = r.location(in: cv)
                if let ip = cv.indexPathForItem(at: pt), let id = dataSource?.itemIdentifier(for: ip) {
                    pinchAnchorID = id
                    pinchAnchorViewportY = viewportCenterY(forItemID: id, in: cv) ?? (cv.bounds.height * 0.5)
                } else {
                    let id = centerVisibleItemID(in: cv)
                    pinchAnchorID = id
                    pinchAnchorViewportY = id.flatMap { viewportCenterY(forItemID: $0, in: cv) } ?? (cv.bounds.height * 0.5)
                }
                cv.panGestureRecognizer.isEnabled = false
                ScrollActivityGate.shared.noteScrollActivity()

            case .changed:
                ScrollActivityGate.shared.noteScrollActivity()
                let mag = max(0.05, Double(r.scale))
                let continuousCols = Double(pinchStartColumns) / mag
                let margin = max(0.55, Double(currentColumns) * 0.14)

                var target = currentColumns
                if continuousCols >= Double(currentColumns) + margin {
                    target = min(16, Int(round(continuousCols)))
                } else if continuousCols <= Double(currentColumns) - margin {
                    target = max(1, Int(round(continuousCols)))
                }

                if target != currentColumns {
                    applyColumnCount(target, in: cv, anchorID: pinchAnchorID, desiredViewportY: pinchAnchorViewportY)
                }

                let residual = (Double(currentColumns) / Double(pinchStartColumns)) * mag
                let damped = CGFloat(min(1.06, max(0.94, 1.0 + (residual - 1.0) * 0.32)))
                cv.transform = CGAffineTransform(scaleX: damped, y: damped)

            case .ended, .cancelled, .failed:
                isPinching = false
                pinchAnchorID = nil
                cv.panGestureRecognizer.isEnabled = true
                // Persist @AppStorage column count once at pinch end instead of on every intermediate step.
                if parent.columnCount != currentColumns {
                    parent.onColumnCountChanged(currentColumns)
                }
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.4) {
                    cv.transform = .identity
                }
                ScrollActivityGate.shared.endScrollingSoon()
                flushDateRangeNow()

            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === longPressRecognizer, let cv = collectionView {
                // Prevent long-press from hijacking an active scroll/deceleration.
                return !cv.isDragging && !cv.isDecelerating && !isPinching
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            guard !isDragSelecting && !isPinching else { return false }
            // Allow pinch to coexist with collection view pan before it locks in, without allowing long-press + pan clashes.
            return gestureRecognizer === pinchRecognizer || other === pinchRecognizer
        }
    }

    private final class PhotoGridCell: UICollectionViewCell {
        static let reuseID = "PhotoGridCell"

        private let tileContainer = UIView()
        private let imageView = UIImageView()
        private let durationBadge: UILabel = {
            let l = UILabel()
            l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            l.textColor = .white
            l.textAlignment = .right
            l.layer.shadowColor = UIColor.black.cgColor
            l.layer.shadowOpacity = 0.85
            l.layer.shadowRadius = 2.5
            l.layer.shadowOffset = CGSize(width: 0, height: 1)
            l.isHidden = true
            return l
        }()
        private var representedSHA: String?
        private var representedBucket: BlobCache.ThumbBucket?
        private var loadTask: Task<Void, Never>?
        private var lastSelectionState: (picked: Bool, selecting: Bool, cols: Int)?

        private static let placeholderColor = UIColor(red: 0.055, green: 0.145, blue: 0.227, alpha: 0.65)
        private static let selectedBackdropColor = UIColor(red: 0.020, green: 0.055, blue: 0.094, alpha: 0.70)
        private static let cyanBorderColor = UIColor(red: 0.34, green: 0.88, blue: 1.0, alpha: 0.85).cgColor

        override init(frame: CGRect) {
            super.init(frame: frame)
            contentView.clipsToBounds = true

            tileContainer.clipsToBounds = true
            contentView.addSubview(tileContainer)

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.backgroundColor = Self.placeholderColor
            tileContainer.addSubview(imageView)

            tileContainer.addSubview(durationBadge)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            tileContainer.bounds = contentView.bounds
            tileContainer.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
            imageView.frame = tileContainer.bounds
            if !durationBadge.isHidden {
                let w = max(0, tileContainer.bounds.width - 10)
                durationBadge.frame = CGRect(x: 5, y: tileContainer.bounds.height - 19, width: w, height: 14)
            }
        }

        var currentImage: UIImage? { imageView.image }

        func setHeroHidden(_ hidden: Bool) {
            if tileContainer.isHidden != hidden {
                tileContainer.isHidden = hidden
            }
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            loadTask?.cancel()
            loadTask = nil
            representedSHA = nil
            representedBucket = nil
            lastSelectionState = nil
            imageView.image = nil
            durationBadge.text = nil
            durationBadge.isHidden = true
            tileContainer.isHidden = false
            tileContainer.transform = .identity
            tileContainer.alpha = 1.0
            tileContainer.layer.cornerRadius = 0
            tileContainer.layer.borderWidth = 0
            contentView.backgroundColor = .clear
        }

        func applyDurationBadge(text: String?, columnCount: Int) {
            let shouldShow = (text != nil && columnCount < 7)
            if shouldShow {
                if durationBadge.text != text { durationBadge.text = text }
                if durationBadge.isHidden {
                    durationBadge.isHidden = false
                    setNeedsLayout()
                }
            } else if !durationBadge.isHidden {
                durationBadge.isHidden = true
            }
        }

        func configure(
            sha: String,
            bucket: BlobCache.ThumbBucket,
            durationLabel: String?,
            isPicked: Bool,
            isSelecting: Bool,
            columnCount: Int,
            clientProvider: @escaping @Sendable () -> FLDSMDFRClient
        ) {
            applyDurationBadge(text: durationLabel, columnCount: columnCount)
            applySelection(isPicked: isPicked, isSelecting: isSelecting, columnCount: columnCount, animated: false)

            if representedSHA == sha && representedBucket == bucket && imageView.image != nil {
                return
            }

            loadTask?.cancel()
            loadTask = nil
            representedSHA = sha
            representedBucket = bucket

            if let hit = BlobCache.shared.memoryImage(for: sha, bucket: bucket) {
                imageView.image = hit
                return
            }

            // Keep any lower-res RAM thumbnail visible while upgrading to .hi (1-col) so zoom never flashes blank.
            imageView.image = BlobCache.shared.bestMemoryImage(for: sha)

            loadTask = Task { @MainActor [weak self] in
                guard let loaded = await BlobCache.shared.loadThumbnail(
                    sha256: sha,
                    bucket: bucket,
                    clientProvider: clientProvider
                ) else {
                    return
                }
                guard let self, self.representedSHA == sha, !Task.isCancelled else { return }
                self.imageView.image = loaded
            }
        }

        func applySelection(isPicked: Bool, isSelecting: Bool, columnCount: Int, animated: Bool) {
            if let last = lastSelectionState,
               last.picked == isPicked && last.selecting == isSelecting && last.cols == columnCount {
                return
            }
            lastSelectionState = (isPicked, isSelecting, columnCount)

            let corner: CGFloat = isPicked ? (columnCount >= 10 ? 4 : 10) : (columnCount == 1 ? 12 : 0)
            let scale: CGFloat = isPicked ? 0.84 : 1.0
            let alpha: CGFloat = (isSelecting && !isPicked) ? 0.82 : 1.0
            let borderW: CGFloat = isPicked ? (columnCount >= 10 ? 1.5 : 2.0) : 0
            let bg: UIColor = isPicked ? Self.selectedBackdropColor : .clear

            let updates = {
                self.contentView.backgroundColor = bg
                self.tileContainer.transform = scale == 1.0 ? .identity : CGAffineTransform(scaleX: scale, y: scale)
                self.tileContainer.alpha = alpha
                self.tileContainer.layer.cornerRadius = corner
                self.tileContainer.layer.borderWidth = borderW
                self.tileContainer.layer.borderColor = borderW > 0 ? Self.cyanBorderColor : nil
            }

            if animated {
                UIView.animate(
                    withDuration: 0.22,
                    delay: 0,
                    usingSpringWithDamping: 0.78,
                    initialSpringVelocity: 0.4,
                    options: [.allowUserInteraction],
                    animations: updates
                )
            } else {
                updates()
            }
        }
    }

    @MainActor
    private final class MonthHeaderReusableView: UICollectionReusableView {
        static let reuseID = "MonthHeaderReusableView"

        private let label = UILabel()
        private var leadingConstraint: NSLayoutConstraint?

        override init(frame: CGRect) {
            super.init(frame: frame)
            label.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
            label.textColor = UIColor(red: 0.74, green: 0.90, blue: 0.98, alpha: 1.0)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)

            let leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
            self.leadingConstraint = leading
            NSLayoutConstraint.activate([
                leading,
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(title: String, compact: Bool) {
            label.text = title
            setCompact(compact)
        }

        func setCompact(_ compact: Bool) {
            leadingConstraint?.constant = compact ? 6 : 10
        }
    }
}
