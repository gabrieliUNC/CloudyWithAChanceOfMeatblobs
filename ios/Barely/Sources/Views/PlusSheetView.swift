import PhotosUI
import SwiftUI

struct PlusSheetView: View {
    let model: GalleryModel
    let openSettingsImmediately: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var showingSettings: Bool
    @State private var pickedItems: [PhotosPickerItem] = []

    @State private var serverURL = CloudSettings.serverURL
    @State private var apiToken = CloudSettings.apiToken
    @State private var cacheStats = BlobCache.CacheStats(thumbsBytes: 0, originalsBytes: 0, videosBytes: 0)
    @State private var testResult: String?
    @State private var isTesting = false

    init(model: GalleryModel, openSettingsImmediately: Bool) {
        self.model = model
        self.openSettingsImmediately = openSettingsImmediately
        _showingSettings = State(initialValue: openSettingsImmediately)
    }

    var body: some View {
        ZStack {
            GlacierTheme.sheetGradient
                .ignoresSafeArea()

            if showingSettings {
                ScrollView {
                    settingsContent
                        .padding(.horizontal, 20)
                        .padding(.top, 22)
                        .padding(.bottom, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                addContent
                    .padding(.horizontal, 20)
                    .padding(.top, 22)
                    .padding(.bottom, 16)
            }
        }
        .task(id: showingSettings) {
            guard showingSettings else { return }
            cacheStats = await BlobCache.shared.stats()
        }
        .onChange(of: pickedItems) { _, newSelection in
            guard !newSelection.isEmpty else { return }
            let chosen = newSelection
            pickedItems = []
            dismiss()
            Task { await model.upload(pickerItems: chosen) }
        }
    }

    private var addContent: some View {
        VStack(spacing: 18) {
            HStack {
                Text("Add to Cloud")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Spacer()
                GlacierCloseButton { dismiss() }
            }

            PhotosPicker(
                selection: $pickedItems,
                maxSelectionCount: 50,
                matching: .any(of: [.images, .videos]),
                preferredItemEncoding: .current
            ) {
                HStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.headline)
                    Text("Choose Photos & Videos")
                        .font(.headline.weight(.semibold))
                }
                .foregroundStyle(GlacierTheme.darkInk)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(GlacierTheme.cyanGradient, in: Capsule())
                .shadow(color: GlacierTheme.cyanStart.opacity(0.35), radius: 12, y: 4)
            }

            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: model.sync.isSyncing ? "arrow.triangle.2.circlepath.icloud" : "icloud.and.arrow.up")
                        .font(.title3)
                        .foregroundStyle(GlacierTheme.cyanEnd)
                        .frame(width: 40, height: 40)
                        .background(GlacierTheme.cyanStart.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sync Camera Roll")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(syncSubtitle)
                            .font(.caption)
                            .foregroundStyle(GlacierTheme.iceMist)
                            .lineLimit(2)
                    }
                    Spacer()

                    Toggle("", isOn: Binding(
                        get: { model.sync.isEnabled },
                        set: { newVal in
                            Task { await model.sync.setEnabled(newVal, model: model) }
                        }
                    ))
                    .labelsHidden()
                    .tint(GlacierTheme.cyanStart)
                }

                if case .syncing(let done, let total) = model.sync.status, total > 0 {
                    let ratio = min(1.0, max(0.02, Double(done) / Double(total)))
                    progressBar(ratio: ratio)
                }

                Toggle("Wi-Fi Only", isOn: Binding(
                    get: { model.sync.wifiOnly },
                    set: { model.sync.setWiFiOnly($0) }
                ))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
                .tint(GlacierTheme.cyanStart)

                Toggle("Sync Videos", isOn: Binding(
                    get: { model.sync.syncVideos },
                    set: { model.sync.setSyncVideos($0) }
                ))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
                .tint(GlacierTheme.cyanStart)

                if model.sync.isEnabled {
                    HStack(spacing: 10) {
                        if model.sync.isSyncing {
                            Button {
                                model.sync.pause()
                            } label: {
                                Label("Pause", systemImage: "pause.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(.white.opacity(0.1), in: Capsule())
                            }
                        } else {
                            Button {
                                model.sync.syncNow(model: model)
                            } label: {
                                Label("Sync Now", systemImage: "arrow.clockwise")
                                    .font(.caption.bold())
                                    .foregroundStyle(GlacierTheme.cyanEnd)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(GlacierTheme.cyanStart.opacity(0.14), in: Capsule())
                            }
                        }

                        if model.sync.existingLibraryCount > 0 && !model.sync.isSyncing {
                            Button {
                                Task { await model.sync.backUpEntireLibrary(model: model) }
                            } label: {
                                Text("Back Up Library (\(model.sync.existingLibraryCount))")
                                    .font(.caption.bold())
                                    .foregroundStyle(GlacierTheme.darkInk)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(GlacierTheme.cyanGradient, in: Capsule())
                            }
                        }
                    }

                    if let bgSummary = model.sync.lastBackgroundSummary {
                        Text(bgSummary)
                            .font(.caption2)
                            .foregroundStyle(GlacierTheme.iceMist.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(16)
            .glacierCard(cornerRadius: 18)

            Spacer()

            HStack(spacing: 10) {
                Image("GlacierLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                if let h = model.health {
                    Text("FLDSMDFR · \(formatBytes(h.usedBytes)) / \(formatBytes(h.totalBytes))")
                        .font(.footnote)
                        .foregroundStyle(GlacierTheme.iceMist)
                } else {
                    Text("FLDSMDFR · Tap gear to configure")
                        .font(.footnote)
                        .foregroundStyle(GlacierTheme.iceMist)
                }

                Spacer()

                Button {
                    withAnimation(.snappy) { showingSettings = true }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.08), in: Circle())
                        .overlay(Circle().stroke(GlacierTheme.rim, lineWidth: 0.8))
                }
            }
        }
    }

    private var settingsContent: some View {
        VStack(spacing: 16) {
            HStack {
                if !openSettingsImmediately {
                    Button {
                        withAnimation(.snappy) { showingSettings = false }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.bold())
                            .foregroundStyle(GlacierTheme.cyanEnd)
                    }
                }
                Text("FLDSMDFR Settings")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Spacer()
                GlacierCloseButton { dismiss() }
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Server URL")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(GlacierTheme.iceMist)
                TextField("https://your-server.example.com", text: $serverURL)
                    .glacierInputField()
                    .keyboardType(.URL)

                Text("API Bearer Token (Keychain)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(GlacierTheme.iceMist)
                SecureField("API Token", text: $apiToken)
                    .glacierInputField()

                Button {
                    let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let parsed = URL(string: trimmedURL),
                          let scheme = parsed.scheme?.lowercased(),
                          (scheme == "https" || scheme == "http"),
                          parsed.host != nil else {
                        testResult = "Failed: Invalid URL"
                        return
                    }
                    isTesting = true
                    testResult = nil
                    CloudSettings.serverURL = trimmedURL
                    CloudSettings.apiToken = apiToken
                    Task {
                        defer { isTesting = false }
                        do {
                            let h = try await FLDSMDFRClient().health()
                            testResult = "Connected (\(h.provider) · \(formatBytes(h.totalBytes)))"
                            await model.refresh()
                        } catch {
                            testResult = "Failed: \(error.localizedDescription)"
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isTesting {
                            ProgressView().tint(GlacierTheme.darkInk).scaleEffect(0.8)
                        }
                        Text(isTesting ? "Testing..." : "Save & Test Connection")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(GlacierTheme.darkInk)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(GlacierTheme.cyanGradient, in: Capsule())
                }
                .disabled(isTesting)

                if let testResult {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(testResult.hasPrefix("Connected") ? GlacierTheme.mint : .orange)
                }
            }
            .padding(16)
            .glacierCard(cornerRadius: 18)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("On-Device Cache")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Text("Photos \(formatBytes(cacheStats.originalsBytes)) / \(formatBytes(BlobCache.maxOriginalBytes))")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(GlacierTheme.iceMist)
                    }
                    Spacer()
                    Button("Clear") {
                        Task {
                            await BlobCache.shared.clear()
                            URLCache.shared.removeAllCachedResponses()
                            model.clearItemsCache()
                            cacheStats = BlobCache.CacheStats(thumbsBytes: 0, originalsBytes: 0, videosBytes: 0)
                        }
                    }
                    .font(.caption.bold())
                    .foregroundStyle(GlacierTheme.cyanEnd)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(GlacierTheme.cyanStart.opacity(0.14), in: Capsule())
                }

                let photoRatio = min(1.0, max(0.0, Double(cacheStats.originalsBytes) / Double(BlobCache.maxOriginalBytes)))
                progressBar(ratio: photoRatio)

                Text("Videos \(formatBytes(cacheStats.videosBytes)) / \(formatBytes(BlobCache.maxVideoBytes))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(GlacierTheme.iceMist)
                let videoRatio = min(1.0, max(0.0, Double(cacheStats.videosBytes) / Double(BlobCache.maxVideoBytes)))
                progressBar(ratio: videoRatio)

                Text("Thumbs \(formatBytes(cacheStats.thumbsBytes)) (All cached) · Total \(formatBytes(cacheStats.totalBytes))")
                    .font(.caption2)
                    .foregroundStyle(GlacierTheme.iceMist.opacity(0.8))
            }
            .padding(16)
            .glacierCard(cornerRadius: 18)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Camera Roll Sync History")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("\(model.sync.backedUpCount) backed up · \(model.sync.existingLibraryCount) skipped")
                        .font(.caption)
                        .foregroundStyle(GlacierTheme.iceMist)
                }
                Spacer()
                Button("Reset") {
                    Task { await model.sync.resetSyncHistory() }
                }
                .font(.caption.bold())
                .foregroundStyle(GlacierTheme.cyanEnd)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(GlacierTheme.cyanStart.opacity(0.14), in: Capsule())
            }
            .padding(16)
            .glacierCard(cornerRadius: 18)
        }
    }

    private func progressBar(ratio: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.08))
            Capsule()
                .fill(GlacierTheme.cyanGradient)
                .scaleEffect(x: max(0.001, ratio), y: 1, anchor: .leading)
                .opacity(ratio > 0 ? 1 : 0)
        }
        .frame(height: 5)
    }

    private var syncSubtitle: String {
        switch model.sync.status {
        case .disabled:
            return "Auto-upload new items directly to Drive"
        case .permissionDenied:
            return "Photos access denied · Enable in iOS Settings"
        case .waitingForWiFi:
            return "Paused · Waiting for Wi-Fi"
        case .scanning:
            return "Scanning Camera Roll..."
        case .syncing(let done, let total):
            if let vid = model.sync.activeVideoProgress {
                return "Backing up \(done) of \(total) · \(vid)"
            }
            return "Backing up \(done) of \(total) directly to Drive..."
        case .paused(let remaining):
            return remaining > 0 ? "Paused · \(remaining) remaining" : "Paused"
        case .upToDate:
            return model.sync.backedUpCount > 0
                ? "Up to date · \(model.sync.backedUpCount) backed up · Background on"
                : "Watching for new items · Background on"
        case .error(let msg):
            return "Sync error: \(msg)"
        }
    }
}
