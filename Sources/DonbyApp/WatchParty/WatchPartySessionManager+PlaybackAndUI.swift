import Foundation
import AppKit
import DonbyCore
import DonbyNetwork

public enum WatchPartyLobbyTab: String, CaseIterable, Sendable {
    case create
    case join
}

public enum WatchPartySheetHost: Sendable {
    case mainWindow
    case playerWindow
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
    @Published var preferredSheetHost: WatchPartySheetHost = .mainWindow
    weak var boundAppState: AppState?
    var pendingInitialSeek: Double?
    var mediaResolveGeneration: UInt64 = 0
    var mediaResolveTask: Task<Void, Never>?
    var toastClearTask: Task<Void, Never>?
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

    // NOTE: these setters call `objectWillChange.send()` explicitly before mutating `uiState`'s
    // own `@Published` storage. Views observe `WatchPartySessionManager` (not `WatchPartyUIState`
    // directly), and a nested ObservableObject's own publisher firing does NOT propagate through
    // a plain computed-property forward, so without this SwiftUI silently never redraws.
    public var isLobbyPresented: Bool {
        get { uiState.isLobbyPresented }
        set {
            objectWillChange.send()
            uiState.isLobbyPresented = newValue
        }
    }

    public var lobbyInitialTab: WatchPartyLobbyTab {
        get { uiState.lobbyInitialTab }
        set {
            objectWillChange.send()
            uiState.lobbyInitialTab = newValue
        }
    }

    public var lobbyPrefillInvite: String? {
        get { uiState.lobbyPrefillInvite }
        set {
            objectWillChange.send()
            uiState.lobbyPrefillInvite = newValue
        }
    }

    public var lobbyContextItem: EmbyItem? {
        get { uiState.lobbyContextItem }
        set {
            objectWillChange.send()
            uiState.lobbyContextItem = newValue
        }
    }

    public var lobbyContextServer: EmbyServerConfig? {
        get { uiState.lobbyContextServer }
        set {
            objectWillChange.send()
            uiState.lobbyContextServer = newValue
        }
    }

    public var lobbyContextLocalURL: URL? {
        get { uiState.lobbyContextLocalURL }
        set {
            objectWillChange.send()
            uiState.lobbyContextLocalURL = newValue
        }
    }

    public var activeToastText: String? {
        get { uiState.activeToastText }
        set {
            objectWillChange.send()
            uiState.activeToastText = newValue
        }
    }

    public var preferredSheetHost: WatchPartySheetHost {
        get { uiState.preferredSheetHost }
        set {
            objectWillChange.send()
            uiState.preferredSheetHost = newValue
        }
    }

    /// `true` once a player has bound live playback driver closures (`onApplyRemoteActions`) to
    /// the manager -- i.e. a player window is actually open and driving this room, as opposed to
    /// the room existing with no attached player (suspended, or not yet launched).
    public var isPlayerDriverBound: Bool { onApplyRemoteActions != nil }

    /// `true` when the local user is free to drive playback locally: either not in a room at all,
    /// or in a room whose control mode currently grants them control.
    public var shouldAllowLocalPlaybackControl: Bool {
        !isInRoom || (activeSnapshot?.canControlPlayback ?? true)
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
        prefillInvite: String? = nil,
        host: WatchPartySheetHost = .mainWindow
    ) {
        lobbyInitialTab = tab
        lobbyContextItem = item
        lobbyContextServer = server
        lobbyContextLocalURL = localURL
        lobbyPrefillInvite = prefillInvite
        preferredSheetHost = host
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
        uiState.pendingInitialSeek = activeSnapshot?.extrapolatedPositionSeconds() ?? 0
        resumePlayerWindow()
        guard let appState = boundAppState else { return }
        if let item = lobbyContextItem {
            Task { await appState.startPlayback(item: item, fromBeginning: false, serverOverride: lobbyContextServer) }
        } else if let localURL = lobbyContextLocalURL {
            appState.playDirectURL(
                url: localURL,
                title: localURL.deletingPathExtension().lastPathComponent,
                startSeconds: max(0, uiState.pendingInitialSeek ?? 0)
            )
        }
    }

    /// Shows a short-lived toast (synced into `overlayStore` for the floating overlay),
    /// auto-clearing after `duration`.
    public func showTransientToast(_ text: String, duration: TimeInterval = 3.0) {
        activeToastText = text
        syncOverlayStore()
        uiState.toastClearTask?.cancel()
        uiState.toastClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.activeToastText = nil
                self?.syncOverlayStore()
            }
        }
    }

    /// Consumes (clears) a pending initial-seek target staged by a media match, preferring the
    /// room's current live-extrapolated position over the staged value when still in a room.
    public func consumePendingInitialSeek() -> Double? {
        guard let saved = uiState.pendingInitialSeek else { return nil }
        uiState.pendingInitialSeek = nil
        return activeSnapshot?.extrapolatedPositionSeconds() ?? saved
    }

    /// Re-surfaces the manual-match sheet for the room's current media, e.g. from the
    /// "find match" CTA on the suspended-player return banner.
    public func reopenManualMatch() {
        pendingManualMatch = activeSnapshot?.media
    }

    /// Reports the local member's canonical media key to the room.
    public func reportLocalMediaKey(_ key: String) {
        Task { [weak self] in
            try? await self?.transport?.reportLocalMediaKey(key)
        }
    }

    /// When a room is created/joined mid-playback with a player already open and driving (host
    /// starts a party from an already-playing player), pulls the live player snapshot and
    /// broadcasts it so the room starts at the host's live timestamp instead of 00:00 paused.
    public func syncBoundPlayerSnapshotToNewRoom() {
        guard let snap = onRequestCurrentPlayerSnapshot?() else { return }
        lastKnownPosition = snap.liveCurrentTime
        lastKnownIsPlaying = snap.isPlaying
        lastKnownRate = Double(snap.playbackSpeed)
        handleLocalPlayPause(isPlaying: snap.isPlaying, position: snap.liveCurrentTime)
        if snap.playbackSpeed != 1.0 {
            handleLocalRateChanged(rate: Double(snap.playbackSpeed))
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
            let offlineItems: [EmbyItem] = DonbyDownloadManager.shared.entries
                .filter { $0.status == .completed }
                .map { $0.hydratedItemSnapshot }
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
        lobbyContextItem = item
        lobbyContextServer = server
        lobbyContextLocalURL = nil
        reportLocalMediaKey(descriptor.canonicalMediaKey)

        if isPlayerWindowSuspended {
            // Player window is closed/suspended: never pop it back open unprompted. Stage the
            // context + seek target only; the user returns explicitly via the return banner.
            uiState.pendingInitialSeek = activeSnapshot?.extrapolatedPositionSeconds() ?? 0
            showTransientToast(L10n.t("watchparty.toast.episode_followed", "已跟随房主切换剧集"))
        } else if isPlayerDriverBound {
            // A player is already open and driving this room (e.g. return-banner path landed
            // here while bound): actually switch the live episode instead of leaving the old one
            // playing underneath the new room state.
            uiState.pendingInitialSeek = activeSnapshot?.extrapolatedPositionSeconds() ?? 0
            showTransientToast(L10n.t("watchparty.toast.episode_followed", "已跟随房主切换剧集"))
            await appState.startPlayback(item: item, fromBeginning: false, serverOverride: server)
        } else {
            uiState.pendingInitialSeek = activeSnapshot?.extrapolatedPositionSeconds() ?? 0
            await appState.startPlayback(item: item, fromBeginning: false, serverOverride: server)
        }
    }

    public func confirmManualMatch(server: EmbyServerConfig, item: EmbyItem) {
        guard let descriptor = pendingManualMatch else { return }
        pendingManualMatch = nil
        uiState.pendingInitialSeek = activeSnapshot?.extrapolatedPositionSeconds() ?? 0
        lobbyContextItem = item
        lobbyContextServer = server
        lobbyContextLocalURL = nil
        Task { [weak self] in
            guard let self, let appState = self.boundAppState else { return }
            await appState.startPlayback(item: item, fromBeginning: false, serverOverride: server)
            self.reportLocalMediaKey(descriptor.canonicalMediaKey)
        }
    }

    public func confirmManualLocalFile(url: URL) {
        guard let descriptor = pendingManualMatch else { return }
        pendingManualMatch = nil
        let seekTarget = max(0, activeSnapshot?.extrapolatedPositionSeconds() ?? 0)
        uiState.pendingInitialSeek = seekTarget
        lobbyContextLocalURL = url
        lobbyContextItem = nil
        if let appState = boundAppState {
            appState.playDirectURL(url: url, title: url.deletingPathExtension().lastPathComponent, startSeconds: seekTarget)
        }
        reportLocalMediaKey(descriptor.canonicalMediaKey)
    }

    public func dismissManualMatch() {
        pendingManualMatch = nil
    }
}
