import SwiftUI

struct SyncStatusPill: View {
    let sync: CameraRollSyncManager
    let isConnected: Bool
    let isLoading: Bool
    let onTap: () -> Void

    private var pillColor: Color {
        switch sync.status {
        case .syncing, .scanning: return GlacierTheme.cyanEnd
        case .waitingForWiFi: return .orange
        default: return isConnected ? GlacierTheme.mint : .orange
        }
    }

    private var pillLabel: String {
        switch sync.status {
        case .syncing(let done, let total): return "Syncing \(done)/\(total)"
        case .scanning: return "Scanning"
        case .waitingForWiFi where sync.isEnabled: return "Wi-Fi Paused"
        default: return isConnected ? "Synced" : (isLoading ? "Syncing" : "Offline")
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Circle()
                    .fill(pillColor)
                    .frame(width: 7, height: 7)
                Text(pillLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .glacierPill()
        }
    }
}

struct DateRangeSubheaderView: View {
    let bannerState: DateRangeBannerState
    let model: GalleryModel

    var body: some View {
        if let rangeText = bannerState.text {
            let count = model.displayCount
            HStack {
                Text(rangeText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(GlacierTheme.iceMist.opacity(0.9))
                Spacer()
                Text("\(count) item\(count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(GlacierTheme.iceMist.opacity(0.6))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }
}

struct PullRefreshOverlayView: View {
    let state: PullRefreshState
    let trigger: CGFloat

    var body: some View {
        if state.pullDistance > 8 || state.isRefreshing {
            GlacierRainRefreshView(
                progress: min(1.0, state.pullDistance / trigger),
                isRefreshing: state.isRefreshing
            )
            .frame(height: state.isRefreshing ? 72 : min(72, state.pullDistance))
            .frame(maxWidth: .infinity)
            .clipped()
            .allowsHitTesting(false)
        }
    }
}

struct GlacierRainRefreshView: View {
    let progress: CGFloat
    let isRefreshing: Bool

    private let dropXOffsets: [CGFloat] = [-9, -3, 3, 9]
    private let dropPhaseOffsets: [Double] = [0.0, 0.35, 0.65, 0.18]

    var body: some View {
        SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isRefreshing && progress < 0.25)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let scale = isRefreshing ? 1.0 : (0.65 + 0.35 * progress)

            ZStack {
                Image("GlacierLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(GlacierTheme.cyanEnd.opacity(isRefreshing ? 0.55 : 0.25), lineWidth: 1)
                    )
                    .shadow(color: GlacierTheme.cyanStart.opacity(isRefreshing ? 0.45 : 0.15), radius: 10)

                ForEach(0..<dropXOffsets.count, id: \.self) { idx in
                    let cycle = (t * (isRefreshing ? 1.55 : 0.9) + dropPhaseOffsets[idx]).truncatingRemainder(dividingBy: 1.0)
                    let yPos = -4.0 + cycle * 16.0
                    let alpha = sin(cycle * .pi) * (isRefreshing ? 1.0 : Double(progress))

                    Capsule()
                        .fill(GlacierTheme.cyanEnd)
                        .frame(width: 2.2, height: 6.5)
                        .shadow(color: GlacierTheme.cyanStart.opacity(0.9), radius: 3)
                        .offset(x: dropXOffsets[idx], y: yPos)
                        .opacity(alpha)
                }
            }
            .scaleEffect(scale)
            .opacity(isRefreshing ? 1.0 : Double(min(1.0, progress * 1.3)))
        }
    }
}
