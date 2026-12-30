import SwiftUI

enum GlacierTheme {
    static let fjordTop = Color(red: 0.024, green: 0.063, blue: 0.102)       // #06101A
    static let fjordBottom = Color(red: 0.047, green: 0.122, blue: 0.200)    // #0C1F33
    static let iceCard = Color(red: 0.055, green: 0.133, blue: 0.212)        // #0E2236
    static let cyanStart = Color(red: 0.220, green: 0.741, blue: 0.973)      // #38BDF8
    static let cyanEnd = Color(red: 0.478, green: 0.894, blue: 1.000)        // #7AE4FF
    static let iceMist = Color(red: 0.557, green: 0.773, blue: 0.890)        // #8EC5E3
    static let mint = Color(red: 0.204, green: 0.827, blue: 0.600)           // #34D399
    static let rim = Color(red: 0.580, green: 0.886, blue: 1.000).opacity(0.22)
    static let darkInk = Color(red: 0.024, green: 0.075, blue: 0.125)

    static let backgroundGradient = LinearGradient(
        colors: [fjordTop, fjordBottom],
        startPoint: .top,
        endPoint: .bottom
    )

    static let sheetGradient = LinearGradient(
        colors: [
            Color(red: 0.039, green: 0.106, blue: 0.173).opacity(0.96),
            fjordTop.opacity(0.98),
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    static let cyanGradient = LinearGradient(
        colors: [cyanStart, cyanEnd],
        startPoint: .leading,
        endPoint: .trailing
    )
}

struct GlacierBackground: View {
    var body: some View {
        ZStack {
            GlacierTheme.backgroundGradient
            RadialGradient(
                colors: [
                    Color(red: 0.72, green: 0.90, blue: 1.0).opacity(0.16),
                    Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.05),
                    .clear,
                ],
                center: .init(x: 0.5, y: 0.0),
                startRadius: 10,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }
}

extension View {
    func glacierCard(cornerRadius: CGFloat = 18) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(GlacierTheme.iceCard.opacity(0.78))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(GlacierTheme.rim, lineWidth: 1)
                    )
            )
    }

    func glacierPill(fillOpacity: Double = 0, borderWidth: CGFloat = 0.8) -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background {
                if fillOpacity > 0 {
                    Capsule().fill(.white.opacity(fillOpacity))
                } else {
                    Capsule().fill(.ultraThinMaterial)
                }
            }
            .overlay(Capsule().stroke(GlacierTheme.rim, lineWidth: borderWidth))
    }

    func glacierInputField() -> some View {
        self
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(10)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
    }
}

struct GlacierCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.footnote.bold())
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.1), in: Circle())
        }
    }
}

func formatBytes(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .decimal, allowedUnits: [.bytes, .kb, .mb, .gb, .tb]))
}
