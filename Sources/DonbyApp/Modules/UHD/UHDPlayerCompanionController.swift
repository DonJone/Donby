#if canImport(DonbyUHDModule)
import SwiftUI
import Combine
import DonbyCore
import DonbyNetwork
import DonbyUHDModule

// MARK: - Player Companion Implementation (Watch Party Sync)

@MainActor
final class UHDPlayerCompanionController: ObservableObject, DonbyPlayerCompanion, WatchPartyAutoAdvanceGating {
    let server: EmbyServerConfig
    weak var appState: AppState?
    private let notifyHost: () -> Void

    @Published var showWatchPartyCreateSheetInPlayer: Bool = false {
        didSet { if oldValue != showWatchPartyCreateSheetInPlayer { notifyHost() } }
    }

    private var isApplyingWatchPartyRemoteState: Bool = false
    private var lastWatchPartyEpoch: Int = -1
    private var lastWatchPartyHostReportUptime: TimeInterval = 0
    private var lastWatchPartyMemberStatus: String = ""
    private var lastHostAlignToastRevision: Int = -1
    private var boundRoomId: String? = nil
    private var uhdSub: AnyCancellable?
    private var syncEngine = WatchPartySyncEngine()

    private var pauseAndGetPosition: (() -> Double)?
    private var playDriver: (() -> Void)?
    private var pauseDriver: (() -> Void)?
    private var seekAccurateDriver: ((Double) -> Void)?
    private var setRateDriver: ((Float) -> Void)?
    private var switchMediaDriver: ((EmbyItem, ResolvedPlaybackResource, Double) -> Void)?
    private var snapshotProvider: (() -> DonbyPlayerStateSnapshot)?

    init(server: EmbyServerConfig, appState: AppState, notifyHost: @escaping () -> Void) {
        self.server = server
        self.appState = appState
        self.notifyHost = notifyHost
        self.uhdSub = Publishers.CombineLatest(
            UHDModuleManager.shared.$isEnabled.removeDuplicates(),
            UHDModuleManager.shared.$activeWatchPartySession.map { $0?.roomId }.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.notifyHost()
                self.bindActiveWatchPartyCallbacksIfNeeded()
            }
        }
    }

    var showsCompanionDrawerTab: Bool {
        UHDModuleManager.shared.activeWatchPartySession != nil
    }

    /// Non-host guests must not let a local episode-end auto-advance silently diverge their
    /// player from the room's media — mirrors `UniversalWatchPartyCompanion`'s guard, and is
    /// consistent with the host-only gate already enforced in `onLocalEpisodeSwitched` below.
    var allowsLocalEpisodeAutoAdvance: Bool {
        guard let wp = UHDModuleManager.shared.activeWatchPartySession else { return true }
        return wp.isHost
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
        self.pauseAndGetPosition = pauseAndGetPosition
        self.playDriver = play
        self.pauseDriver = pause
        self.seekAccurateDriver = seekAccurate
        self.setRateDriver = setRate
        self.switchMediaDriver = switchMedia
        self.snapshotProvider = snapshot
        bindActiveWatchPartyCallbacksIfNeeded()
    }

    func onAppear() {
        bindActiveWatchPartyCallbacksIfNeeded()
    }

    func onMediaOrFirstFrameChanged(
        item: EmbyItem,
        mediaSource: MediaSourceInfo,
        enableDanmaku: Bool,
        hasRenderedFirstFrame: Bool
    ) async {
        // Danmaku loading is handled universally by DanmakuPlayerController for all servers.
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
        guard let wp = UHDModuleManager.shared.activeWatchPartySession, hasRenderedFirstFrame && !isOpeningMedia else { return }
        if wp.isHost {
            if isPlaying && !didHandlePlaybackEnded && (nowUptime - lastWatchPartyHostReportUptime) >= 1.0 {
                lastWatchPartyHostReportUptime = nowUptime
                wp.sendPlayback(state: "playing", positionSeconds: livePos, rate: Double(playbackSpeed))
            }
        } else {
            let desiredStatus = isWaitingForSeekOrBuffer ? "buffering" : "ready"
            if desiredStatus != lastWatchPartyMemberStatus {
                lastWatchPartyMemberStatus = desiredStatus
                wp.sendMemberStatus(desiredStatus)
            }
        }
    }

    func onPlaybackEnded(livePos: Double, playbackSpeed: Float) {
        if let wp = UHDModuleManager.shared.activeWatchPartySession, wp.isHost {
            wp.sendPlayback(state: "ended", positionSeconds: livePos, rate: Double(playbackSpeed))
        }
    }

    func onLocalPlayPauseChanged(isPlaying: Bool, livePos: Double, playbackSpeed: Float) {
        guard !isApplyingWatchPartyRemoteState,
              let wp = UHDModuleManager.shared.activeWatchPartySession,
              wp.isHost else { return }
        wp.sendPlayback(state: isPlaying ? "playing" : "paused", positionSeconds: livePos, rate: Double(playbackSpeed))
    }

    func onLocalSeek(seconds: Double, isPlaying: Bool, playbackSpeed: Float) {
        guard !isApplyingWatchPartyRemoteState,
              let wp = UHDModuleManager.shared.activeWatchPartySession,
              wp.isHost else { return }
        wp.sendPlayback(state: isPlaying ? "playing" : "paused", positionSeconds: seconds, rate: Double(playbackSpeed))
    }

    func onLocalRateChanged(rate: Double, isPlaying: Bool, livePos: Double) {
        guard !isApplyingWatchPartyRemoteState,
              let wp = UHDModuleManager.shared.activeWatchPartySession,
              wp.isHost else { return }
        wp.sendPlayback(state: isPlaying ? "playing" : "paused", positionSeconds: livePos, rate: rate)
    }

    func onLocalEpisodeSwitched(assetId: String, positionSeconds: Double, playbackSpeed: Float) {
        guard !isApplyingWatchPartyRemoteState,
              let wp = UHDModuleManager.shared.activeWatchPartySession,
              wp.isHost else { return }
        wp.sendSwitch(assetId: assetId, positionSeconds: positionSeconds, rate: Double(playbackSpeed), playing: true)
    }

    func onPlayerClose() {
        if UHDModuleManager.shared.activeWatchPartySession != nil {
            UHDModuleManager.shared.leaveOrEndActiveWatchParty(endRoom: false)
        }
    }

    private func bindActiveWatchPartyCallbacksIfNeeded() {
        guard let wp = UHDModuleManager.shared.activeWatchPartySession else {
            boundRoomId = nil
            syncEngine.reset()
            return
        }
        guard boundRoomId != wp.roomId || wp.onRoomSnapshot == nil else { return }
        if boundRoomId != wp.roomId {
            syncEngine.reset()
        }
        boundRoomId = wp.roomId

        wp.onRoomSnapshot = { [weak self] room in
            self?.handleWatchPartySnapshot(room, session: wp)
        }
        wp.onStaleRevision = { [weak self] latest in
            guard let self, wp.isHost, latest != nil, let snap = self.snapshotProvider?() else { return }
            wp.sendPlayback(
                state: snap.isPlaying ? "playing" : "paused",
                positionSeconds: snap.liveCurrentTime,
                rate: Double(snap.playbackSpeed)
            )
        }
        wp.onTerminated = { [weak self] reason in
            self?.appState?.showToast(reason, icon: "person.2.slash")
            if UHDModuleManager.shared.activeWatchPartySession?.roomId == wp.roomId {
                UHDModuleManager.shared.activeWatchPartySession = nil
            }
        }
        if let existing = wp.snapshot {
            handleWatchPartySnapshot(existing, session: wp)
        }
    }

    private func handleWatchPartySnapshot(_ room: UHDWatchPartyRoomSnapshot, session wp: UHDWatchPartySession) {
        guard let snap = snapshotProvider?() else { return }
        if wp.isHost {
            if room.phase == "aligning", let pauseAndPos = pauseAndGetPosition {
                isApplyingWatchPartyRemoteState = true
                let exactPos = pauseAndPos()
                isApplyingWatchPartyRemoteState = false
                wp.sendPlayback(state: "paused", positionSeconds: exactPos, rate: Double(snap.playbackSpeed))
                if lastHostAlignToastRevision != room.revision {
                    lastHostAlignToastRevision = room.revision
                    appState?.showToast(L10n.t("uhd.watch_party.toast.member_joined_paused", "新成员加入，已暂停等待对齐"), icon: "person.2.wave.2")
                }
            } else if room.phase == "preparing" && snap.hasRenderedFirstFrame && !snap.isOpeningMedia {
                wp.sendPlayback(
                    state: snap.isPlaying ? "playing" : "paused",
                    positionSeconds: snap.liveCurrentTime,
                    rate: Double(snap.playbackSpeed)
                )
            }
            return
        }

        if room.media.assetId != snap.currentMediaSourceId && room.epoch != lastWatchPartyEpoch {
            lastWatchPartyEpoch = room.epoch
            _ = syncEngine.consumeEpochIfNew(room.epoch)
            let srv = wp.server
            let targetPos = room.extrapolatedPositionSeconds(estimatedServerNowMs: wp.estimatedServerNowMs)
            let preset = appState?.preferredVersionPreset ?? .higherBitrate
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isEp = room.media.itemType.lowercased() == "episode"
                let stub = EmbyItem(
                    id: room.media.itemId,
                    name: L10n.t("uhd.watch_party.placeholder_item_name", "同看影片"),
                    serverId: srv.serverId,
                    type: isEp ? "Episode" : "Movie",
                    uhdMediaType: isEp ? "episode" : "movie"
                )
                let detailed = (try? await UHDStreamClient.shared.fetchItemDetail(server: srv, item: stub)) ?? stub
                if let res = try? await UHDStreamClient.shared.resolvePlaybackResource(
                    server: srv,
                    item: detailed,
                    preferredSourceId: room.media.assetId,
                    preferredPreset: preset
                ) {
                    self.isApplyingWatchPartyRemoteState = true
                    self.switchMediaDriver?(detailed, res, targetPos)
                    self.isApplyingWatchPartyRemoteState = false
                }
            }
            return
        }

        guard snap.hasRenderedFirstFrame && !snap.isOpeningMedia else { return }
        isApplyingWatchPartyRemoteState = true
        defer { isApplyingWatchPartyRemoteState = false }

        let targetRate = max(0.25, min(3.0, room.rate))
        let targetPos = room.extrapolatedPositionSeconds(estimatedServerNowMs: wp.estimatedServerNowMs)
        let shouldPlay = (room.phase == "playing")
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)

        let actions = syncEngine.reconcile(
            localPosition: snap.liveCurrentTime,
            localRate: Double(snap.playbackSpeed),
            localIsPlaying: snap.isPlaying,
            localIsBuffering: lastWatchPartyMemberStatus == "buffering",
            targetPosition: targetPos,
            targetRate: targetRate,
            targetIsPlaying: shouldPlay,
            explicitSeek: false,
            nowMs: nowMs
        )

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
            if playState {
                playDriver?()
            } else {
                pauseDriver?()
            }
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
        AnyView(UHDPlayerTopBarControlsView(controller: self, activeDrawer: activeDrawer))
    }

    func makeContextMenuItems(activeDrawer: Binding<PlayerDrawerTab?>) -> AnyView {
        AnyView(UHDPlayerContextMenuItemsView(controller: self, activeDrawer: activeDrawer))
    }

    func makeDrawerContent(accentTint: Color) -> AnyView {
        AnyView(UHDPlayerDrawerContentView(controller: self, accentTint: accentTint))
    }

    func wrapPlayerSheets(_ content: AnyView, currentItem: EmbyItem, currentMediaSource: MediaSourceInfo) -> AnyView {
        AnyView(
            content.modifier(
                UHDPlayerSheetsModifier(
                    controller: self,
                    currentItem: currentItem,
                    currentMediaSource: currentMediaSource
                )
            )
        )
    }
}

private struct UHDPlayerTopBarControlsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: UHDPlayerCompanionController
    @ObservedObject private var uhd = UHDModuleManager.shared
    @Binding var activeDrawer: PlayerDrawerTab?

    var body: some View {
        if let wp = uhd.activeWatchPartySession {
            WatchPartyTopStatusPill(session: wp) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDrawer = (activeDrawer == .watchParty) ? nil : .watchParty
                }
            }
        }
    }
}

private struct UHDPlayerContextMenuItemsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: UHDPlayerCompanionController
    @ObservedObject private var uhd = UHDModuleManager.shared
    @Binding var activeDrawer: PlayerDrawerTab?

    var body: some View {
        if uhd.isActive(for: controller.server) {
            Button(uhd.activeWatchPartySession != nil ? L10n.t("uhd.watch_party.open_panel", "打开同看面板") : L10n.t("uhd.watch_party.room_menu", "同看房间...")) {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .watchParty }
            }
        }
    }
}

private struct UHDPlayerDrawerContentView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: UHDPlayerCompanionController
    @ObservedObject private var uhd = UHDModuleManager.shared
    let accentTint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let wp = uhd.activeWatchPartySession {
                WatchPartyActiveRoomDrawerView(
                    session: wp,
                    accentColor: accentTint,
                    onCopyToast: { msg, icon in appState.showToast(msg, icon: icon) },
                    onLeave: {
                        uhd.leaveOrEndActiveWatchParty(endRoom: false)
                        appState.showToast(L10n.t("uhd.watch_party.toast.left", "已退出同看房间"), icon: "rectangle.portrait.and.arrow.right")
                    },
                    onEnd: {
                        uhd.leaveOrEndActiveWatchParty(endRoom: true)
                        appState.showToast(L10n.t("uhd.watch_party.toast.ended", "已结束同看房间"), icon: "xmark.circle.fill")
                    }
                )
            } else {
                PlayerDrawerGlassCard {
                    Text(L10n.t("uhd.watch_party.room", "同看房间"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                    Text(L10n.t("uhd.watch_party.invite_hint", "邀请好友同步进度观影"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.68))

                    Button {
                        controller.showWatchPartyCreateSheetInPlayer = true
                    } label: {
                        HStack {
                            Image(systemName: "person.2.wave.2.fill")
                            Text(L10n.t("uhd.watch_party.create_room", "创建同看房间"))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(appState.isMonochromeTheme ? .black : .white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9).fill(accentTint))
                        .contentShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct UHDPlayerSheetsModifier: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: UHDPlayerCompanionController
    let currentItem: EmbyItem
    let currentMediaSource: MediaSourceInfo

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $controller.showWatchPartyCreateSheetInPlayer) {
                UHDWatchPartyCreateSheet(
                    server: controller.server,
                    item: currentItem,
                    preferredSourceId: currentMediaSource.id
                )
                .environmentObject(appState)
                .preferredColorScheme(.dark)
            }
    }
}
#endif
