import SwiftUI
import DonbyCore

/// Shared visual chrome for the danmaku settings cards (`DanmakuSettingsView`,
/// `DanmakuPrioritySettingsCard`): subtle fill, glass card container and round icon button.
enum DanmakuSettingsChrome {
    /// Low-contrast fill used for chips, rows and icon button backgrounds.
    static func subtleFill(isLight: Bool) -> Color {
        isLight ? Color.black.opacity(0.05) : Color.white.opacity(0.06)
    }
}

/// Glass card container: padding 18, corner radius 12, palette card background and 0.6pt separator stroke.
struct DanmakuSettingsCardContainer<Content: View>: View {
    @EnvironmentObject private var appState: AppState

    private let spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DonbyGlassPalette.cardBorder(for: appState.surfaceStyle), lineWidth: 0.6)
        )
    }
}

/// 26pt round icon button with a tooltip; dims to 0.35 opacity when disabled.
struct DanmakuIconActionButton: View {
    @EnvironmentObject private var appState: AppState
    @State private var isHovered: Bool = false

    let symbol: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void

    init(_ symbol: String, help: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.help = help
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .frame(width: 26, height: 26)
                .background {
                    if appState.surfaceStyle.isFrosted {
                        DonbyOpticalGlassShapeBackground(
                            shape: Circle(),
                            isLight: appState.isLightMode,
                            isFrosted: true,
                            isHovered: isHovered && !disabled
                        )
                    } else {
                        Circle().fill(DanmakuSettingsChrome.subtleFill(isLight: appState.isLightMode))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .help(help)
    }
}
