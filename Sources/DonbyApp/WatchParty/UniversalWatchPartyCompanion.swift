import SwiftUI
import Combine
import DonbyCore
import DonbyNetwork

/// Lets `PlayerView+PlaybackEngine` ask any watch-party-aware companion whether a local,
/// un-notified playback action (episode-end auto-advance) may proceed right now, without
/// PlaybackEngine depending on a concrete companion type or on the optional UHD module —
/// this keeps the `DONBY_PURE=1` compile-time seam intact.
@MainActor
public protocol WatchPartyAutoAdvanceGating: AnyObject {
    var allowsLocalEpisodeAutoAdvance: Bool { get }
}

@MainActor
final class UniversalWatchPartyCompanion: DonbyPlayerCompanion, WatchPartyAutoAdvanceGating {
    let server: EmbyServerConfig
    weak var appState: AppState?
    private let notifyHost: () -> Void
    private let manager = WatchPartySessionManager.shared

    private var playDriver: (() -> Void)?
    private var pauseDriver: (() -> Void)?
    private var seekAccurateDriver: ((Double) -> Void)?
    private var setRateDriver: ((Float) -> Void)?
    private var switchMediaDriver: ((EmbyItem, ResolvedPlaybackResource, Double) -> Void)?
    private var snapshotProvider: (() -> DonbyPlayerStateSnapshot)?

    private var currentItem: EmbyItem?
    private var lastNotifiedDescriptor: WatchPartyMediaDescriptor?
    private var resolveTask: Task<Void, Never>?
    private var managerSub: AnyCancellable?

    init(server: EmbyServerConfig, appState: AppState, notifyHost: @escaping () -> Void) {
        self.server = server
        self.appState = appState
        self.notifyHost = notifyHost
        self.managerSub = Publishers.CombineLatest(
            manager.$activeSnapshot.map { $0?.roomCode }.removeDuplicates(),
            manager.chatStore.$unreadCount.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            Task { @MainActor in
                self?.notifyHost()
            }
        }
    }

    var showsCompanionDrawerTab: Bool { true }

    /// Non-host guests in `.hostOnly` rooms must not let a local episode-end auto-advance
    /// silently diverge their player from the room's media — see `onLocalEpisodeSwitched`.
    var allowsLocalEpisodeAutoAdvance: Bool {
        guard manager.isInRoom else { return true }
        return manager.activeSnapshot?.canControlPlayback ?? true
    }

    func bindDriver(
        pauseAndGetPosition: @escaping () -> Double,
        play: @escaping () -> Void,
        pause: @escaping () -> Void,
        seekAccurate: @escaping (Double) -> Void,
        setRate: @escaping (Float) -> Void,
        switchMedia: @escaping (EmbyItem, ResolvedPlaybackResource, Double) -> Void,
        snapshot: @escaping () -> DonbyPlayerStateSnapshot
    ) {
        self.playDriver = play
        self.pauseDriver = pause
        self.seekAccurateDriver = seekAccurate
        self.setRateDriver = setRate
        self.switchMediaDriver = switchMedia
        self.snapshotProvider = snapshot
        wireManagerCallbacks()
    }

    func onAppear() {
        wireManagerCallbacks()
    }

    func onMediaOrFirstFrameChanged(
        item: EmbyItem,
        mediaSource: MediaSourceInfo,
        enableDanmaku: Bool,
        hasRenderedFirstFrame: Bool
    ) async {
        currentItem = item
        let descriptor = makeDescriptor(for: item)
        if manager.isInRoom && hasRenderedFirstFrame {
            manager.reportLocalMediaKey(descriptor.canonicalMediaKey)
        }
        if manager.isInRoom && hasRenderedFirstFrame && descriptor != lastNotifiedDescriptor {
            lastNotifiedDescriptor = descriptor
            if manager.pendingManualMatch != nil {
                manager.pendingManualMatch = nil
            }
            let alreadyMatchesRoomMedia = manager.activeSnapshot?.media.map {
                isItemMatchingDescriptor(item, descriptor: $0)
            } ?? false
            if !alreadyMatchesRoomMedia {
                manager.handleLocalMediaChanged(descriptor: descriptor)
            }
        }
    }

    func onProgressTick(
        nowUptime: TimeInterval,
        livePos: Double,
        isPlaying: Bool,
        hasRenderedFirstFrame: Bool,
        isOpeningMedia: Bool,
        isWaitingForSeekOrBuffer: Bool,
        didHandlePlaybackEnded: Bool,
        playbackSpeed: Float
    ) {
        guard manager.isInRoom,
              hasRenderedFirstFrame,
              !isOpeningMedia,
              !didHandlePlaybackEnded else { return }
        manager.handleProgressTick(
            position: livePos,
            rate: Double(playbackSpeed),
            isPlaying: isPlaying,
            isBuffering: isWaitingForSeekOrBuffer
        )
    }

    func onPlaybackEnded(livePos: Double, playbackSpeed: Float) {
        guard manager.isInRoom else { return }
        manager.handleLocalPlayPause(isPlaying: false, position: livePos)
    }

    func onLocalPlayPauseChanged(isPlaying: Bool, livePos: Double, playbackSpeed: Float) {
        guard manager.isInRoom else { return }
        manager.handleLocalPlayPause(isPlaying: isPlaying, position: livePos)
    }

    func onLocalSeek(seconds: Double, isPlaying: Bool, playbackSpeed: Float) {
        guard manager.isInRoom else { return }
        manager.handleLocalSeek(position: seconds)
    }

    func onLocalRateChanged(rate: Double, isPlaying: Bool, livePos: Double) {
        guard manager.isInRoom else { return }
        manager.handleLocalRateChanged(rate: rate)
    }

    func onLocalEpisodeSwitched(assetId: String, positionSeconds: Double, playbackSpeed: Float) {
        guard manager.isInRoom, let item = currentItem else { return }
        // Defense in depth: `handleLocalMediaChanged` already drops the broadcast internally
        // when the caller lacks control permission, but gate here too so intent is explicit at
        // the call site and mirrors the host-only check `UHDPlayerCompanionController` performs.
        guard manager.activeSnapshot?.canControlPlayback ?? true else { return }
        let descriptor = makeDescriptor(for: item)
        lastNotifiedDescriptor = descriptor
        manager.handleLocalMediaChanged(descriptor: descriptor)
    }

    func onPlayerClose() {
        resolveTask?.cancel()
        resolveTask = nil
        manager.onApplyRemoteActions = nil
        manager.onRequestResolveMedia = nil
        manager.onRequestCurrentPlayerSnapshot = nil
        // Closing the player keeps the room alive (MainWindow shows a "return to player" banner);
        // only the explicit Leave Room action in the drawer should end/leave the session.
        if manager.isInRoom {
            manager.suspendPlayerWindow()
        }
    }

    func makeVideoOverlay(
        isEnabled: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        timeProvider: @escaping () -> (Double, TimeInterval)
    ) -> AnyView {
        AnyView(EmptyView())
    }

    func makeTopBarControls(activeDrawer: Binding<PlayerDrawerTab?>) -> AnyView {
        AnyView(
            WatchPartyTopBarPill(
                manager: manager,
                isDrawerActive: activeDrawer.wrappedValue == .watchParty,
                item: currentItem,
                server: server,
                onTap: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeDrawer.wrappedValue = (activeDrawer.wrappedValue == .watchParty) ? nil : .watchParty
                    }
                }
            )
        )
    }

    func makeContextMenuItems(activeDrawer: Binding<PlayerDrawerTab?>) -> AnyView {
        AnyView(
            Button(
                manager.isInRoom
                    ? L10n.t("watchparty.drawer.open_panel", "打开同看面板")
                    : L10n.t("watchparty.entry.watch_together", "同看房间...")
            ) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDrawer.wrappedValue = .watchParty
                }
            }
        )
    }

    func makeDrawerContent(accentTint: Color) -> AnyView {
        AnyView(
            WatchPartyDrawerView(
                manager: manager,
                onDismiss: { [weak self] in
                    self?.notifyHost()
                }
            )
        )
    }

    func wrapPlayerSheets(_ content: AnyView, currentItem: EmbyItem, currentMediaSource: MediaSourceInfo) -> AnyView {
        content
    }

    // MARK: - Private Sync & Media Resolution

    private func wireManagerCallbacks() {
        manager.onApplyRemoteActions = { [weak self] actions, _ in
            self?.applySyncActions(actions)
        }
        manager.onRequestResolveMedia = { [weak self] descriptor in
            self?.resolveAndSwitchMedia(descriptor)
        }
        manager.onRequestCurrentPlayerSnapshot = { [weak self] in
            self?.snapshotProvider?()
        }
        triggerImmediateCatchUpIfNeeded()
    }

    /// Forces an immediate reconciliation against the room's current state on (re)bind — e.g.
    /// reopening a player window that was suspended mid Watch Party. Without this, a stale
    /// position/rate/play-state only self-corrects on the next regular progress tick (or the
    /// next incidental remote push), which can lag noticeably right after a resume.
    /// `isBuffering: false` is a deliberate approximation: the one-shot snapshot available here
    /// carries no live buffering flag, and it only affects heartbeat/buffering reporting, not
    /// the position/rate/play-state reconciliation this call exists to trigger.
    private func triggerImmediateCatchUpIfNeeded() {
        guard manager.isInRoom,
              manager.activeSnapshot != nil,
              let snap = snapshotProvider?(),
              snap.hasRenderedFirstFrame,
              !snap.isOpeningMedia else { return }
        manager.handleProgressTick(
            position: snap.liveCurrentTime,
            rate: Double(snap.playbackSpeed),
            isPlaying: snap.isPlaying,
            isBuffering: false
        )
    }

    private func applySyncActions(_ actions: WatchPartySyncActions) {
        guard let snap = snapshotProvider?(),
              snap.hasRenderedFirstFrame,
              !snap.isOpeningMedia else { return }

        manager.isApplyingRemoteState = true
        defer { manager.isApplyingRemoteState = false }

        if let newRate = actions.targetRate {
            let clamped = Float(max(0.25, min(3.0, newRate)))
            if abs(snap.playbackSpeed - clamped) > 0.02 {
                setRateDriver?(clamped)
            }
        }
        if let seekTarget = actions.seekTarget {
            seekAccurateDriver?(max(0, seekTarget))
        }
        if let playState = actions.playStateChange {
            if playState && !snap.isPlaying {
                playDriver?()
            } else if !playState && snap.isPlaying {
                pauseDriver?()
            }
        }
    }

    private func resolveAndSwitchMedia(_ descriptor: WatchPartyMediaDescriptor) {
        if let current = currentItem, isItemMatchingDescriptor(current, descriptor: descriptor) {
            lastNotifiedDescriptor = descriptor
            manager.pendingManualMatch = nil
            return
        }

        resolveTask?.cancel()
        let targetServer = server
        let preset = appState?.preferredVersionPreset ?? .higherBitrate
        let targetPos = manager.activeSnapshot?.extrapolatedPositionSeconds() ?? 0

        resolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !targetServer.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.manager.resolveAcrossServersAndAutoLaunch(descriptor)
                return
            }

            let matchResult = await WatchPartyMediaMatcher.resolve(
                descriptor,
                using: EmbyClient.shared,
                server: targetServer,
                serverURL: targetServer.mainLineURL
            )
            guard !Task.isCancelled else { return }

            guard case .matched(let matchedItem) = matchResult else {
                // Active server has no match for this descriptor -- fall back to the manager's
                // cross-server/offline resolver instead of giving up immediately with a bare
                // manual-match prompt.
                self.manager.resolveAcrossServersAndAutoLaunch(descriptor)
                return
            }

            do {
                let resource = try await EmbyClient.shared.resolvePlaybackResource(
                    server: targetServer,
                    item: matchedItem,
                    preferredPreset: preset
                )
                guard !Task.isCancelled else { return }
                self.manager.pendingManualMatch = nil
                self.lastNotifiedDescriptor = descriptor
                self.manager.isApplyingRemoteState = true
                self.switchMediaDriver?(matchedItem, resource, max(0, targetPos))
                self.manager.isApplyingRemoteState = false
                self.manager.lobbyContextItem = matchedItem
                self.manager.lobbyContextServer = targetServer
                self.manager.reportLocalMediaKey(descriptor.canonicalMediaKey)
                self.manager.showTransientToast(L10n.t("watchparty.toast.episode_followed", "已跟随房主切换剧集"))
            } catch {
                self.manager.resolveAcrossServersAndAutoLaunch(descriptor)
                DonbyLogger.shared.log(
                    "WatchParty media resolution failed: \(error.localizedDescription)",
                    level: .warning,
                    subsystem: "WatchParty"
                )
            }
        }
    }

    private func makeDescriptor(for item: EmbyItem) -> WatchPartyMediaDescriptor {
        let localFilename = item.path.map { URL(fileURLWithPath: $0).lastPathComponent }
        return WatchPartyMediaDescriptor(
            serverFingerprint: WatchPartyMediaMatcher.stableServerFingerprint(for: server),
            itemId: item.id,
            providerIds: WatchPartyMediaDescriptor.normalizedProviderIds(item.providerIds),
            seriesName: item.seriesName,
            seasonNumber: item.parentIndexNumber,
            episodeNumber: item.indexNumber,
            title: item.name,
            runtimeTicks: item.runTimeTicks,
            localFilename: localFilename
        )
    }

    private func isItemMatchingDescriptor(_ item: EmbyItem, descriptor: WatchPartyMediaDescriptor) -> Bool {
        let localStableFP = WatchPartyMediaMatcher.stableServerFingerprint(for: server)
        let localHostFP = WatchPartyMediaDescriptor.normalizeServerFingerprint(server.activeBaseURL)
            ?? WatchPartyMediaDescriptor.normalizeServerFingerprint(server.mainLineURL)
        let localHostHashedFP = localHostFP.map { WatchPartySecurity.hashServerFingerprint($0) }
        let fingerprintMatches: Bool = {
            guard let remoteFP = descriptor.serverFingerprint, !remoteFP.isEmpty else { return true }
            let bareRemote = remoteFP.hasPrefix("sha256:") ? String(remoteFP.dropFirst("sha256:".count)) : remoteFP
            return bareRemote == localStableFP
                || bareRemote == localHostHashedFP
                || remoteFP == localHostFP
        }()
        if let itemId = descriptor.itemId, !itemId.isEmpty,
           item.id == itemId,
           fingerprintMatches {
            return true
        }
        let localProviders = WatchPartyMediaDescriptor.normalizedProviderIds(item.providerIds)
        if !descriptor.providerIds.isEmpty && !localProviders.isEmpty {
            for (k, v) in descriptor.providerIds {
                if localProviders[k]?.caseInsensitiveCompare(v) == .orderedSame {
                    if descriptor.seasonNumber == item.parentIndexNumber &&
                        descriptor.episodeNumber == item.indexNumber {
                        return true
                    }
                }
            }
        }
        return false
    }
}
