import Foundation
import AppKit
import DonbyCore
import DonbyNetwork

public enum WatchPartyLobbyTab: String, CaseIterable, Sendable {
    case create
    case join
}

/// Private associated-state box for the AppState-facing C-end APIs below. Kept as a side table
/// (rather than stored properties directly on `WatchPartySessionManager`) so this file can own
/// its own published state without editing the core file further.
@MainActor
final class WatchPartyUIState: ObservableObject {
    @Published var isLobbyPresented: Bool = false
    @Published var lobbyInitialTab: WatchPartyLobbyTab = .create
    @Published var lobbyPrefillInvite: String?
    @Published var lobbyContextItem: EmbyItem?
    @Published var lobbyContextServer: EmbyServerConfig?
    @Published var lobbyContextLocalURL: URL?
    @Published var activeToastText: String?
    weak var boundAppState: AppState?
    var pendingInitialSeek: Double?
    var mediaResolveGeneration: UInt64 = 0
    var mediaResolveTask: Task<Void, Never>?
}

extension WatchPartySessionManager {
    private static var uiStateBox: [ObjectIdentifier: WatchPartyUIState] = [:]

    var uiState: WatchPartyUIState {
        let key = ObjectIdentifier(self)
        if let existing = Self.uiStateBox[key] { return existing }
        let created = WatchPartyUIState()
        Self.uiStateBox[key] = created
        return created
    }

    public var boundAppState: AppState? {
        get { uiState.boundAppState }
        set { uiState.boundAppState = newValue }
    }

    public var isLobbyPresented: Bool {
        get { uiState.isLobbyPresented }
        set { uiState.isLobbyPresented = newValue }
    }

    public var lobbyInitialTab: WatchPartyLobbyTab {
        get { uiState.lobbyInitialTab }
        set { uiState.lobbyInitialTab = newValue }
    }

    public var lobbyPrefillInvite: String? {
        get { uiState.lobbyPrefillInvite }
        set { uiState.lobbyPrefillInvite = newValue }
    }

    public var lobbyContextItem: EmbyItem? {
        get { uiState.lobbyContextItem }
        set { uiState.lobbyContextItem = newValue }
    }

    public var lobbyContextServer: EmbyServerConfig? {
        get { uiState.lobbyContextServer }
        set { uiState.lobbyContextServer = newValue }
    }

    public var lobbyContextLocalURL: URL? {
        get { uiState.lobbyContextLocalURL }
        set { uiState.lobbyContextLocalURL = newValue }
    }

    public var activeToastText: String? {
        get { uiState.activeToastText }
        set { uiState.activeToastText = newValue }
    }

    public func bindAppState(_ appState: AppState) {
        uiState.boundAppState = appState
    }

    // MARK: - Lobby & Deep Links

    public func openLobby(
        tab: WatchPartyLobbyTab = .create,
        item: EmbyItem? = nil,
        server: EmbyServerConfig? = nil,
        localURL: URL? = nil,
        prefillInvite: String? = nil
    ) {
        lobbyInitialTab = tab
        lobbyContextItem = item
        lobbyContextServer = server
        lobbyContextLocalURL = localURL
        lobbyPrefillInvite = prefillInvite
        isLobbyPresented = true
    }

    @discardableResult
    public func handleDeepLinkURL(_ url: URL) -> Bool {
        guard WatchPartyInviteParser.parse(url.absoluteString) != nil else { return false }
        openLobby(tab: .join, prefillInvite: url.absoluteString)
        return true
    }

    public var shareableDeepLink: String? {
        guard let snapshot = activeSnapshot, snapshot.backend == .universalRelay else { return nil }
        return WatchPartyInviteParser.makeDeepLink(
            roomCode: snapshot.roomCode,
            joinToken: snapshot.inviteCode,
            relayURL: WatchPartySettings.effectiveRelayURL
        )
    }

    public var shareableInviteText: String? {
        guard let snapshot = activeSnapshot, snapshot.backend == .universalRelay else { return nil }
        return WatchPartyInviteParser.makeShareText(
            title: snapshot.media?.title,
            roomCode: snapshot.roomCode,
            joinToken: snapshot.inviteCode,
            relayURL: WatchPartySettings.effectiveRelayURL
        )
    }

    public var bufferingMemberNames: [String] {
        (activeSnapshot?.members ?? [])
            .filter { $0.isConnected && $0.isBuffering }
            .map { $0.displayName }
    }

    public func resumeAnyway() {
        guard let transport else { return }
        Task {
            try? await transport.resumeAnyway()
        }
    }

    /// Re-opens/focuses the player window for the currently matched media (or the active
    /// playback session), clearing the suspended-player banner.
    public func returnToPlayer() {
        resumePlayerWindow()
        guard let appState = boundAppState else { return }
        if let item = lobbyContextItem {
            Task { await appState.startPlayback(item: item, fromBeginning: false, serverOverride: lobbyContextServer) }
        }
    }

    // MARK: - Multi-Server Auto-Launch & Manual Match

    /// Entry point called by the core manager whenever a fresh media descriptor arrives
    /// (guest joins mid-playback, or host switches episode).
    func resolveAcrossServersAndAutoLaunch(_ descriptor: WatchPartyMediaDescriptor) {
        guard let appState = boundAppState else {
            pendingManualMatch = descriptor
            return
        }

        // Monotonic generation guard: cancel any in-flight resolve so a slower, earlier lookup
        // (e.g. from the episode just left) can never land after a faster, newer one and
        // overwrite the correct match with stale media.
        uiState.mediaResolveTask?.cancel()
        uiState.mediaResolveGeneration &+= 1
        let generation = uiState.mediaResolveGeneration

        uiState.mediaResolveTask = Task { [weak self] in
            guard let self else { return }
            if let match = await WatchPartyMediaMatcher.resolveAcrossServers(
                descriptor: descriptor,
                servers: appState.servers,
                preferredServerId: appState.activeServer?.id.uuidString
            ) {
                guard !Task.isCancelled, self.uiState.mediaResolveGeneration == generation else { return }
                await self.applyResolvedMatch(match.item, server: match.server, descriptor: descriptor)
                return
            }

            guard !Task.isCancelled, self.uiState.mediaResolveGeneration == generation else { return }
            let offlineItems: [EmbyItem] = []
            if let offlineMatch = WatchPartyMediaMatcher.resolveOfflineMatch(descriptor: descriptor, offlineItems: offlineItems) {
                guard !Task.isCancelled, self.uiState.mediaResolveGeneration == generation else { return }
                await self.applyResolvedMatch(offlineMatch, server: appState.activeServer, descriptor: descriptor)
                return
            }

            guard !Task.isCancelled, self.uiState.mediaResolveGeneration == generation else { return }
            await MainActor.run {
                self.pendingManualMatch = descriptor
            }
        }
    }

    private func applyResolvedMatch(_ item: EmbyItem, server: EmbyServerConfig?, descriptor: WatchPartyMediaDescriptor) async {
        guard let appState = boundAppState else { return }
        let hasDriverBound = isInRoom && !isPlayerWindowSuspended && lastHandledMediaDescriptor != nil
        if hasDriverBound {
            activeToastText = L10n.t("watchparty.toast.episode_followed", "已跟随房主切换剧集")
            syncOverlayStore()
            handleLocalMediaChanged(descriptor: descriptor)
        } else {
            uiState.pendingInitialSeek = self.activeSnapshot?.positionSeconds ?? 0
            lobbyContextItem = item
            lobbyContextServer = server
            await appState.startPlayback(item: item, fromBeginning: false, serverOverride: server)
        }
    }

    public func confirmManualMatch(server: EmbyServerConfig, item: EmbyItem) {
        guard let descriptor = pendingManualMatch else { return }
        pendingManualMatch = nil
        lobbyContextItem = item
        lobbyContextServer = server
        Task { [weak self] in
            guard let self, let appState = self.boundAppState else { return }
            await appState.startPlayback(item: item, fromBeginning: false, serverOverride: server)
            Task {
                try? await self.transport?.reportLocalMediaKey(descriptor.itemId)
            }
        }
    }

    public func confirmManualLocalFile(url: URL) {
        guard pendingManualMatch != nil else { return }
        pendingManualMatch = nil
        lobbyContextLocalURL = url
        Task { [weak self] in
            try? await self?.transport?.reportLocalMediaKey(url.lastPathComponent)
        }
    }

    public func dismissManualMatch() {
        pendingManualMatch = nil
    }
}
