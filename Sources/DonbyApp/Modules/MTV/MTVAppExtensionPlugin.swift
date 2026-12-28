import SwiftUI
import DonbyCore
import DonbyMTVModule

@MainActor
public final class MTVAppExtensionPlugin: DonbyMTVUIExtensionPlugin {
    public static let shared = MTVAppExtensionPlugin()

    public let moduleIdentifier = DonbyMTVModule.moduleIdentifier

    private init() {}

    public static func registerIfNeeded() {
        DonbyMTVModule.install(providers: [
            UHDMTVSourceAdapter(),
            EmbyMTVSourceAdapter(),
            LocalMTVSourceAdapter(),
            OpenSubsonicMTVProvider(),
            WebDAVMTVProvider(),
            M3UPlaylistMTVProvider(),
            AppleMusicRouteAMTVProvider()
        ])
        DonbyMTVExtensionCenter.shared.register(shared)
    }

    public var isEnabled: Bool {
        MTVViewModel.shared.isEnabled
    }

    public var isAggregateServersEnabled: Bool {
        MTVViewModel.shared.isAggregateServersEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        MTVViewModel.shared.setEnabled(enabled)
    }

    public func setAggregateServersEnabled(_ enabled: Bool) {
        MTVViewModel.shared.setAggregateServersEnabled(enabled)
    }

    public func makeSidebarItem(isSelected: Bool, onSelect: @escaping () -> Void) -> AnyView {
        AnyView(MTVSidebarItemView(isSelected: isSelected, onSelect: onSelect))
    }

    public func makeMainView() -> AnyView {
        AnyView(MTVMainView(viewModel: MTVViewModel.shared))
    }

    public func makeSettingsCard() -> AnyView {
        AnyView(MTVSettingsCardView(viewModel: MTVViewModel.shared))
    }

    public func wrapRootSheets(_ content: AnyView) -> AnyView {
        AnyView(
            content
                .modifier(MTVRootSheetsModifier(viewModel: MTVViewModel.shared))
        )
    }

    public func makePlayerCompanion(
        server: EmbyServerConfig,
        appState: AppState,
        notifyHost: @escaping () -> Void
    ) -> (any DonbyPlayerCompanion)? {
        MTVPlayerCompanionController(server: server, appState: appState, notifyHost: notifyHost)
    }
}

// MARK: - Sidebar Entry View

private struct MTVSidebarItemView: View {
    @EnvironmentObject private var appState: AppState
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        let style = appState.surfaceStyle
        let selectedFg = DonbyGlassPalette.sidebarSelectedForeground(for: style)
        let iconFg = isSelected
            ? selectedFg
            : (isHovered ? DonbyGlassPalette.primaryText(for: style) : DonbyGlassPalette.secondaryText(for: style))

        Button {
            onSelect()
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "music.mic")
                    .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconFg)
                    .frame(width: 20, alignment: .center)

                Text(L10n.t("mtv.sidebar.title", "MTV"))
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? selectedFg : DonbyGlassPalette.primaryText(for: style))
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(rowBackground(style: style))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private func rowBackground(style: DonbySurfaceStyle) -> some View {
        if isSelected {
            let fill: Color = appState.isMonochromeTheme
                ? (style == .lightFrosted ? Color.white.opacity(0.88) : Color.white.opacity(0.16))
                : appState.accentColor
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(fill)
        } else if isHovered {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.07))
        } else {
            Color.clear
        }
    }
}

// MARK: - Root Sheets Container

private struct MTVRootSheetsModifier: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $viewModel.presentedArtist) { artist in
                MTVArtistDetailSheet(viewModel: viewModel, artist: artist)
                    .environmentObject(appState)
                    .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                    .preferredColorScheme(appState.colorScheme)
                    .tint(appState.accentColor)
            }
            .sheet(item: $viewModel.editingMetadataItem) { item in
                MTVMetadataEditorSheet(viewModel: viewModel, item: item)
                    .environmentObject(appState)
                    .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                    .preferredColorScheme(appState.colorScheme)
                    .tint(appState.accentColor)
            }
            .sheet(isPresented: $viewModel.showPlaylistsSheet) {
                MTVPlaylistsAndQueueSheet(viewModel: viewModel)
                    .environmentObject(appState)
                    .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                    .preferredColorScheme(appState.colorScheme)
                    .tint(appState.accentColor)
            }
            .sheet(isPresented: $viewModel.showExternalSourcesSheet) {
                MTVExternalSourcesSheet(viewModel: viewModel)
                    .environmentObject(appState)
                    .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                    .preferredColorScheme(appState.colorScheme)
                    .tint(appState.accentColor)
            }
            .sheet(isPresented: $viewModel.showUHDPartitionSheet) {
                MTVUHDPartitionPickerSheet(viewModel: viewModel)
                    .environmentObject(appState)
                    .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                    .preferredColorScheme(appState.colorScheme)
                    .tint(appState.accentColor)
            }
    }
}
