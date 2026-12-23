import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DonbyCore
import DonbyNetwork

/// Clean Liquid Glass picker shown when cross-server auto-match fails for a Watch Party
/// media descriptor (host switched to something the guest can't locate automatically).
public struct WatchPartyManualMatchSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = WatchPartySessionManager.shared

    public let descriptor: WatchPartyMediaDescriptor

    @State private var query: String = ""
    @State private var results: [(server: EmbyServerConfig, item: EmbyItem)] = []
    @State private var isSearching: Bool = false
    @State private var searchTask: Task<Void, Never>?

    public init(descriptor: WatchPartyMediaDescriptor) {
        self.descriptor = descriptor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("watchparty.manual_match.title", "Select Matching Video"))
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(L10n.f("watchparty.manual_match.subtitle", "Could not automatically find \"%@\" in your libraries.", displayTitle))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    .lineLimit(2)
            }

            TextField(L10n.t("watchparty.manual_match.search_placeholder", "Search across your servers..."), text: $query)
                .donbyFlatTextField(isLight: appState.isLightMode)
                .onChange(of: query) { _ in scheduleSearch() }

            Group {
                if isSearching {
                    HStack {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Spacer()
                    }
                    .padding(.vertical, 24)
                } else if results.isEmpty {
                    Text(L10n.t("watchparty.manual_match.no_results", "No matching videos found"))
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
                } else {
                    ScrollView {
                        VStack(spacing: 7) {
                            ForEach(results, id: \.item.id) { entry in
                                candidateRow(entry)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                }
            }

            Button {
                presentLocalFilePicker()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "film")
                    Text(L10n.t("watchparty.manual_match.pick_local", "Choose Local Video File..."))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .donbyLiquidGlassCapsule()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            HStack {
                Spacer()
                Button(L10n.t("common.cancel", "取消")) {
                    manager.dismissManualMatch()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
        }
        .padding(22)
        .frame(width: 440)
        .background(DonbyWindowBackdrop(style: appState.surfaceStyle, role: .sheet))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.cardBorder(for: appState.surfaceStyle), lineWidth: 0.8)
        )
        .onAppear {
            query = descriptor.seriesName ?? descriptor.title
            scheduleSearch()
        }
    }

    private var displayTitle: String {
        descriptor.seriesName ?? descriptor.title
    }

    private func candidateRow(_ entry: (server: EmbyServerConfig, item: EmbyItem)) -> some View {
        Button {
            manager.confirmManualMatch(server: entry.server, item: entry.item)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.item.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                    Text("\(entry.server.name) · \(entry.item.episodeCodeString ?? entry.item.productionYear.map { String($0) } ?? "")")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.6))
            }
            .padding(10)
            .background(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            return
        }
        searchTask = Task { [trimmed] in
            try? await Task.sleep(nanoseconds: 260_000_000)
            guard !Task.isCancelled, let appState = manager.boundAppState else { return }
            await MainActor.run { isSearching = true }
            let found = await WatchPartyMediaMatcher.searchCandidates(
                query: trimmed,
                servers: appState.servers,
                preferredServerId: appState.activeServer?.id.uuidString
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                results = found
                isSearching = false
            }
        }
    }

    private func presentLocalFilePicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .audiovisualContent]
        }
        if panel.runModal() == .OK, let url = panel.url {
            manager.confirmManualLocalFile(url: url)
        }
    }
}

/// Compact Liquid Glass banner shown on MainWindow (and reusable from PlayerView) whenever a
/// Watch Party session is live but its player window has been suspended/closed.
public struct WatchPartyActiveReturnBanner: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = WatchPartySessionManager.shared

    public init() {}

    public var body: some View {
        // Keyed on "no player currently driving this room" rather than the narrower
        // `isPlayerWindowSuspended` flag, so the banner also covers a room created/joined
        // before any player has launched at all.
        if manager.isInRoom && !manager.isPlayerDriverBound {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(L10n.t("watchparty.entry.active_banner_title", "Watch Party Active"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                        if let code = manager.activeSnapshot?.roomCode, !code.isEmpty {
                            Text(code)
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    if let title = manager.activeSnapshot?.media?.title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                Spacer()
                if manager.activeSnapshot?.backend == .universalRelay, let invite = manager.shareableInviteText ?? manager.shareableDeepLink, !invite.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invite, forType: .string)
                        manager.showTransientToast(L10n.t("watchparty.toast.invite_copied", "邀请已复制"))
                    } label: {
                        Text(L10n.t("watchparty.entry.copy_invite", "Copy Invite"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                returnCTA
                Button {
                    Task { await manager.leaveOrEndRoom(endForAll: manager.activeSnapshot?.isHost ?? false) }
                } label: {
                    Text(manager.activeSnapshot?.isHost ?? false
                        ? L10n.t("watchparty.drawer.end", "结束房间")
                        : L10n.t("watchparty.drawer.leave", "离开房间"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.78))
            .clipShape(Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
            )
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var returnCTA: some View {
        if manager.lobbyContextItem != nil || manager.lobbyContextLocalURL != nil {
            Button {
                manager.returnToPlayer()
            } label: {
                Text(L10n.t("watchparty.entry.return_to_player", "Return to Player"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        } else if manager.activeSnapshot?.media != nil {
            Button {
                manager.reopenManualMatch()
            } label: {
                Text(L10n.t("watchparty.entry.find_match", "Find Match"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        } else {
            Text(L10n.t("watchparty.entry.waiting_host_media", "等待房主开始播放"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
        }
    }
}

/// Shared sheet-presentation host so both `MainWindowView` and `PlayerView` can mount the
/// Watch Party Lobby + Manual Match sheets without duplicating `.sheet` wiring.
public struct WatchPartyGlobalSheetsModifier: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = WatchPartySessionManager.shared
    public let host: WatchPartySheetHost

    public init(host: WatchPartySheetHost = .mainWindow) {
        self.host = host
    }

    private var isLobbyPresentedHere: Bool {
        manager.isLobbyPresented && manager.preferredSheetHost == host
    }

    private var isManualMatchPresentedHere: Bool {
        guard manager.pendingManualMatch != nil, !manager.isLobbyPresented else { return false }
        return manager.isPlayerDriverBound ? (host == .playerWindow) : (host == .mainWindow)
    }

    public func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { isLobbyPresentedHere },
                set: { if !$0 { manager.isLobbyPresented = false } }
            )) {
                WatchPartyLobbySheet(
                    initialItem: manager.lobbyContextItem,
                    server: manager.lobbyContextServer
                )
                .environmentObject(appState)
                .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                .preferredColorScheme(appState.colorScheme)
            }
            .sheet(isPresented: Binding(
                get: { isManualMatchPresentedHere },
                set: { if !$0 { manager.pendingManualMatch = nil } }
            )) {
                if let descriptor = manager.pendingManualMatch {
                    WatchPartyManualMatchSheet(descriptor: descriptor)
                        .environmentObject(appState)
                        .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                        .preferredColorScheme(appState.colorScheme)
                }
            }
    }
}

public extension View {
    func withWatchPartyGlobalSheets(host: WatchPartySheetHost = .mainWindow) -> some View {
        modifier(WatchPartyGlobalSheetsModifier(host: host))
    }
}
