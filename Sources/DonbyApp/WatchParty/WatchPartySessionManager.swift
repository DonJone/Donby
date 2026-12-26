import Foundation
import AppKit
import Combine
import DonbyCore
import DonbyNetwork

/// Isolated 4Hz-ish telemetry (drift/RTT/clock offset) so updates NEVER re-render PlayerView/Drawer
/// subscribers that only care about room/chat state.
@MainActor
public final class WatchPartyTelemetryStore: ObservableObject {
    @Published public var localDriftMs: Int = 0
    @Published public var estimatedRttMs: Int = 0
    @Published public var clockOffsetMs: Int = 0

    public init() {}

    func reset() {
        localDriftMs = 0
        estimatedRttMs = 0
        clockOffsetMs = 0
    }
}

@MainActor
public final class WatchPartyChatStore: ObservableObject {
    @Published public var messages: [WatchPartyChatMessage] = []
    @Published public var unreadCount: Int = 0
    @Published public var latestToastMessage: WatchPartyChatMessage?
    @Published public var isChatFocused: Bool = false

    private var toastDismissTask: Task<Void, Never>?

    public init() {}

    public func setChatFocused(_ focused: Bool) {
        isChatFocused = focused
        if focused { unreadCount = 0 }
    }

    public func markRead() {
        unreadCount = 0
    }

    func append(_ message: WatchPartyChatMessage, localMemberId: String?, isFromRemote: Bool) {
        guard !messages.contains(where: { $0.id == message.id }) else { return }
        messages.append(message)
        if messages.count > 200 {
            messages.removeFirst(messages.count - 200)
        }
        guard message.senderId != localMemberId else { return }
        if !isChatFocused {
            unreadCount += 1
            latestToastMessage = message
            toastDismissTask?.cancel()
            toastDismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if self?.latestToastMessage?.id == message.id {
                        self?.latestToastMessage = nil
                    }
                }
            }
        }
    }

    func mergeRecent(_ incoming: [WatchPartyChatMessage]) {
        for message in incoming where !messages.contains(where: { $0.id == message.id }) {
            messages.append(message)
        }
        if messages.count > 200 {
            messages.removeFirst(messages.count - 200)
        }
    }

    func reset() {
        messages = []
        unreadCount = 0
        latestToastMessage = nil
        toastDismissTask?.cancel()
        toastDismissTask = nil
    }
}

/// Diff-checked overlay state for the floating player overlay (buffering barrier, host
/// resume-anyway control, active toast), kept in lockstep with `activeSnapshot` via
/// `syncOverlayStore()` so the overlay UI never needs to touch `activeSnapshot` directly.
@MainActor
public final class WatchPartyOverlayStore: ObservableObject {
    @Published public var isBufferingBarrierActive: Bool = false
    @Published public var bufferingMemberNames: [String] = []
    @Published public var canForceResumeBuffering: Bool = false
    @Published public var activeToastText: String?
    public init() {}
}

@MainActor
public final class WatchPartySessionManager: ObservableObject {
    public static let shared = WatchPartySessionManager()

    @Published public private(set) var activeSnapshot: WatchPartyRoomSnapshot?
    @Published public internal(set) var connectionState: WatchPartyConnectionState = .disconnected
    @Published public internal(set) var phase: WatchPartyPhase = .idle
    @Published public var personalOffsetSeconds: Double = 0
    @Published public var lastError: String?
    @Published public internal(set) var isBusy: Bool = false
    @Published public var pendingManualMatch: WatchPartyMediaDescriptor?
    @Published public internal(set) var jellyfinGroups: [JellyfinSyncPlayGroupSummary] = []
    @Published public private(set) var isPlayerWindowSuspended: Bool = false
    @Published public var isLobbyPresented: Bool = false
    @Published public var lobbyInitialTab: WatchPartyLobbyTab = .create
    @Published public var lobbyPrefillInvite: String?
    @Published public var lobbyContextItem: EmbyItem?
    @Published public var lobbyContextServer: EmbyServerConfig?
    @Published public var lobbyContextLocalURL: URL?
    @Published public var activeToastText: String?
    @Published public var preferredSheetHost: WatchPartySheetHost = .mainWindow
    public weak var boundAppState: AppState?
    var pendingInitialSeek: Double?
    var mediaResolveGeneration: UInt64 = 0
    var mediaResolveTask: Task<Void, Never>?
    var toastClearTask: Task<Void, Never>?

    public let telemetryStore = WatchPartyTelemetryStore()
    public let chatStore = WatchPartyChatStore()
    public let overlayStore = WatchPartyOverlayStore()

    // Read-only compatibility accessors (pre-slice call sites).
    public var localDriftMs: Int { telemetryStore.localDriftMs }
    public var chatMessages: [WatchPartyChatMessage] { chatStore.messages }
    public var unreadChatCount: Int { chatStore.unreadCount }

    public var isInRoom: Bool { activeSnapshot != nil }

    public var onApplyRemoteActions: ((WatchPartySyncActions, WatchPartyMediaDescriptor?) -> Void)?
    public var onRequestResolveMedia: ((WatchPartyMediaDescriptor) -> Void)?
    public var onRequestCurrentPlayerSnapshot: (() -> DonbyPlayerStateSnapshot?)?
    public var isApplyingRemoteState: Bool = false

    var transport: (any WatchPartyTransport)?
    private var eventTask: Task<Void, Never>?
    var syncEngine = WatchPartySyncEngine()
    private var clockEstimator = WatchPartyClockOffsetEstimator()
    private var localLastMutationMs: Int64?
    private var lastSnapshotReceivedUptime: TimeInterval = 0
    private var lastHeartbeatUptime: TimeInterval = 0
    private var lastReportedBuffering: Bool = false
    var lastKnownPosition: Double = 0
    var lastKnownRate: Double = 1.0
    var lastKnownIsPlaying: Bool = false
    var lastKnownIsBuffering: Bool = false
    var lastHandledMediaDescriptor: WatchPartyMediaDescriptor?

    // Serial, coalesced local-mutation send queue (replaces ad-hoc unstructured Tasks so rapid
    // seeks/scrubs don't race each other out of order on the wire).
    private var sendQueueTask: Task<Void, Never>?
    private var pendingSend: PendingSend?
    /// True only while `sendQueueTask` is a cancellable debounce sleep (no network call yet
    /// started). Lets `enqueueSend` tell an idle timer apart from an in-flight send so it never
    /// cancels an already-running `performSend`.
    private var isDebounceTimerPending: Bool = false

    private struct PendingSend {
        var action: String
        var positionSeconds: Double?
        var playbackRate: Double?
        var media: WatchPartyMediaDescriptor?
        var isBuffering: Bool?
        var baseEpoch: Int64?
        var scheduledAtUptime: TimeInterval
    }

    init() {}

    // MARK: - Room Lifecycle (Universal Relay)

    @discardableResult
    public func createUniversalRoom(
        media: WatchPartyMediaDescriptor?,
        displayName: String,
        controlMode: WatchPartyControlMode = WatchPartySettings.defaultControlMode,
        pauseOnBuffering: Bool = WatchPartySettings.pauseOnBuffering
    ) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        await DonbyAppExtensionCenter.shared.onBeforeStartUniversalWatchParty?()
        await teardownCurrentSession(notifyRemote: true)

        let resolvedName = normalizedDisplayName(displayName)
        let relayURL = WatchPartySettings.effectiveRelayURL
        let client = WatchPartyRelayClient()

        do {
            connectionState = .connecting
            phase = .connecting
            let snapshot = try await client.createRoom(
                relayURL: relayURL,
                displayName: resolvedName,
                controlMode: controlMode,
                pauseOnMemberBuffering: pauseOnBuffering,
                media: media
            )
            if let resolvedMedia = snapshot.media ?? media {
                lastHandledMediaDescriptor = resolvedMedia
            }
            attachTransport(client, initialSnapshot: snapshot)
            return true
        } catch {
            connectionState = .disconnected
            phase = .error
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
            DonbyLogger.shared.log("WatchParty createUniversalRoom failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    @discardableResult
    public func joinUniversalRoom(inviteCode: String, displayName: String) async -> Bool {
        guard !isBusy else { return false }
        guard let parsed = WatchPartyInviteParser.parse(inviteCode) else {
            lastError = WatchPartyInviteParser.looksLikeLegacyUHDCode(inviteCode)
                ? L10n.t("watchparty.error.uhd_invite_hint", "这像是 UHDNow 原生同看码，请在 UHDNow 片库中心加入")
                : L10n.t("watchparty.error.invalid_invite", "邀请码或链接格式无效")
            return false
        }

        isBusy = true
        lastError = nil
        defer { isBusy = false }

        await DonbyAppExtensionCenter.shared.onBeforeStartUniversalWatchParty?()
        await teardownCurrentSession(notifyRemote: true)

        let resolvedName = normalizedDisplayName(displayName)
        let relayURL = WatchPartySettings.effectiveRelayURL
        let client = WatchPartyRelayClient()

        do {
            connectionState = .connecting
            phase = .connecting
            let snapshot = try await client.joinRoom(
                relayURL: relayURL,
                inviteCode: "\(parsed.roomCode):\(parsed.joinToken)",
                displayName: resolvedName
            )
            attachTransport(client, initialSnapshot: snapshot)
            return true
        } catch {
            connectionState = .disconnected
            phase = .error
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
            DonbyLogger.shared.log("WatchParty joinUniversalRoom failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    // MARK: - Room Controls & Chat

    public func sendChat(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let transport else { return }
        do {
            try await transport.sendChat(trimmed)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func setChatFocused(_ focused: Bool) {
        chatStore.setChatFocused(focused)
    }

    public func markChatRead() {
        chatStore.markRead()
    }

    public func setPersonalOffset(_ seconds: Double) {
        syncEngine.setPersonalOffset(seconds)
        personalOffsetSeconds = syncEngine.personalOffsetSeconds
        if let roomCode = activeSnapshot?.roomCode {
            WatchPartySettings.setPersonalOffset(personalOffsetSeconds, for: roomCode)
        }
        forceResync()
    }

    public func setControlMode(_ mode: WatchPartyControlMode) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setControlMode", controlMode: mode, locked: nil, targetMemberId: nil, pauseOnMemberBuffering: nil)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func setLocked(_ locked: Bool) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setLocked", controlMode: nil, locked: locked, targetMemberId: nil, pauseOnMemberBuffering: nil)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func kickMember(_ memberId: String) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "kick", controlMode: nil, locked: nil, targetMemberId: memberId, pauseOnMemberBuffering: nil)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func transferHost(to memberId: String) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "transferHost", controlMode: nil, locked: nil, targetMemberId: memberId, pauseOnMemberBuffering: nil)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func setPauseOnBuffering(_ enabled: Bool) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setPauseOnBuffering", controlMode: nil, locked: nil, targetMemberId: nil, pauseOnMemberBuffering: enabled)
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    public func bindCurrentMedia(_ descriptor: WatchPartyMediaDescriptor) async {
        guard let snapshot = activeSnapshot, snapshot.canControlPlayback else { return }
        lastHandledMediaDescriptor = descriptor
        pendingManualMatch = nil
        enqueueSend(action: "setMedia", positionSeconds: lastKnownPosition, playbackRate: lastKnownRate, media: descriptor, isBuffering: nil, baseEpoch: Int64(snapshot.epoch))
    }

    public func forceResync() {
        guard let snapshot = activeSnapshot else { return }
        reconcileAgainstSnapshot(snapshot, explicitSeek: true)
    }

    public func leaveOrEndRoom(endForAll: Bool = false) async {
        await teardownCurrentSession(notifyRemote: true, endForAll: endForAll)
    }

    /// Closes the player UI while keeping the watch-party session alive, so the user can
    /// return to it later (e.g. via a "return to player" banner) without leaving/ending the room.
    public func suspendPlayerWindow() {
        guard isInRoom else { return }
        isPlayerWindowSuspended = true
    }

    /// Clears the suspended-player flag when the player window is reopened for the active room.
    public func resumePlayerWindow() {
        isPlayerWindowSuspended = false
    }

    public func clearError() {
        lastError = nil
    }

    // MARK: - Player Hooks

    public func handleLocalPlayPause(isPlaying: Bool, position: Double) {
        lastKnownIsPlaying = isPlaying
        lastKnownPosition = position
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback else { return }
        recordLocalMutation()
        enqueueSend(action: isPlaying ? "play" : "pause", positionSeconds: position, playbackRate: lastKnownRate, media: nil, isBuffering: false, baseEpoch: Int64(snapshot.epoch))
    }

    public func handleLocalSeek(position: Double) {
        lastKnownPosition = position
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback else { return }
        recordLocalMutation()
        // Coalesced: rapid scrubs collapse into the latest position within the debounce window.
        enqueueSend(action: "seek", positionSeconds: position, playbackRate: lastKnownRate, media: nil, isBuffering: nil, baseEpoch: Int64(snapshot.epoch), coalesceKey: "seek", debounceMs: 120)
    }

    public func handleLocalRateChanged(rate: Double) {
        lastKnownRate = rate
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback else { return }
        recordLocalMutation()
        enqueueSend(action: "rate", positionSeconds: lastKnownPosition, playbackRate: rate, media: nil, isBuffering: nil, baseEpoch: Int64(snapshot.epoch))
    }

    public func handleLocalMediaChanged(descriptor: WatchPartyMediaDescriptor) {
        lastHandledMediaDescriptor = descriptor
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback else { return }
        // Defense-in-depth: never let a non-host guest in a host-only universal room broadcast
        // a media change, even if `canControlPlayback` is ever relaxed upstream.
        guard snapshot.controlMode != .hostOnly || snapshot.isHost else { return }
        recordLocalMutation()
        enqueueSend(action: "setMedia", positionSeconds: 0, playbackRate: lastKnownRate, media: descriptor, isBuffering: nil, baseEpoch: Int64(snapshot.epoch))
    }

    public func handleProgressTick(position: Double, rate: Double, isPlaying: Bool, isBuffering: Bool) {
        lastKnownPosition = position
        lastKnownRate = rate
        lastKnownIsPlaying = isPlaying
        lastKnownIsBuffering = isBuffering

        guard let snapshot = activeSnapshot, let transport else { return }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let bufferingChanged = (isBuffering != lastReportedBuffering)
        if bufferingChanged || (nowUptime - lastHeartbeatUptime) >= 1.5 {
            lastHeartbeatUptime = nowUptime
            lastReportedBuffering = isBuffering
            Task {
                try? await transport.sendPlaybackUpdate(
                    action: isBuffering ? "buffering" : "heartbeat",
                    positionSeconds: position,
                    playbackRate: rate,
                    media: nil,
                    isBuffering: isBuffering
                )
            }
        }

        if !snapshot.isHost || snapshot.controlMode == .shared {
            reconcileAgainstSnapshot(snapshot, explicitSeek: false)
        }
    }

    // MARK: - Serial / Coalesced Send Queue

    private func enqueueSend(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?,
        baseEpoch: Int64?,
        coalesceKey: String? = nil,
        debounceMs: Int = 0
    ) {
        let entry = PendingSend(
            action: action,
            positionSeconds: positionSeconds,
            playbackRate: playbackRate,
            media: media,
            isBuffering: isBuffering,
            baseEpoch: baseEpoch,
            scheduledAtUptime: ProcessInfo.processInfo.systemUptime
        )

        if debounceMs > 0, coalesceKey != nil {
            // Coalesce: replace any not-yet-sent pending entry of the same kind, debounce the
            // drain. Cancelling here only ever stops an idle sleep timer, never an in-flight send.
            pendingSend = entry
            if isDebounceTimerPending {
                sendQueueTask?.cancel()
            }
            isDebounceTimerPending = true
            sendQueueTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(debounceMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                await self?.drainPendingSend()
            }
            return
        }

        // Non-coalesced actions tail-chain after whatever is currently in flight instead of
        // cancelling it, so an already-running network send is never abandoned mid-flight and
        // ordering stays strict FIFO. A still-pending coalesced debounce timer is cancelled (safe:
        // it is only a sleep) and its entry flushed immediately ahead of this new one.
        let previousTask = sendQueueTask
        let wasDebounceTimerPending = isDebounceTimerPending
        let previousPending = pendingSend
        pendingSend = nil
        isDebounceTimerPending = false
        sendQueueTask = Task { [weak self] in
            if wasDebounceTimerPending {
                previousTask?.cancel()
            } else {
                _ = await previousTask?.value
            }
            if let previousPending {
                await self?.performSend(previousPending)
            }
            await self?.performSend(entry)
        }
    }

    private func drainPendingSend() async {
        guard let entry = pendingSend else { return }
        pendingSend = nil
        isDebounceTimerPending = false
        await performSend(entry)
    }

    private func performSend(_ entry: PendingSend) async {
        guard let transport else { return }
        do {
            try await transport.sendPlaybackUpdate(
                action: entry.action,
                positionSeconds: entry.positionSeconds,
                playbackRate: entry.playbackRate,
                media: entry.media,
                isBuffering: entry.isBuffering,
                baseEpoch: entry.baseEpoch
            )
        } catch {
            lastError = WatchPartyErrorFormatter.localizedMessage(for: error)
        }
    }

    // MARK: - Internal Transport & Reconciliation

    func attachTransport(_ newTransport: any WatchPartyTransport, initialSnapshot: WatchPartyRoomSnapshot) {
        transport = newTransport
        syncEngine.reset()
        clockEstimator.reset()
        telemetryStore.reset()
        personalOffsetSeconds = WatchPartySettings.personalOffset(for: initialSnapshot.roomCode)
        syncEngine.setPersonalOffset(personalOffsetSeconds)
        localLastMutationMs = nil
        lastReportedBuffering = false
        lastHeartbeatUptime = 0
        pendingManualMatch = nil
        connectionState = .connected

        handleIncomingSnapshot(initialSnapshot, forceExplicitSeek: true)

        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in newTransport.events {
                guard !Task.isCancelled else { break }
                self?.handleTransportEvent(event)
            }
            // The for-await loop only exits when the underlying stream finishes. If we still think
            // we have a live transport and didn't initiate the teardown ourselves, that means the
            // connection dropped out from under us -- reflect that as reconnecting, not a silent
            // frozen "connected" state.
            guard let self, !Task.isCancelled, self.transport != nil else { return }
            self.connectionState = .reconnecting
            self.phase = .reconnecting
        }
    }

    func teardownCurrentSession(notifyRemote: Bool, endForAll: Bool = false) async {
        eventTask?.cancel()
        eventTask = nil
        sendQueueTask?.cancel()
        sendQueueTask = nil
        pendingSend = nil

        if let existing = transport {
            transport = nil
            if notifyRemote {
                if endForAll || activeSnapshot?.isHost == true {
                    await existing.endRoom()
                } else {
                    await existing.leaveRoom()
                }
            } else {
                await existing.disconnect()
            }
        }

        activeSnapshot = nil
        connectionState = .disconnected
        phase = .idle
        chatStore.reset()
        pendingManualMatch = nil
        telemetryStore.reset()
        localLastMutationMs = nil
        lastHandledMediaDescriptor = nil
        isPlayerWindowSuspended = false
        syncEngine.reset()
        clockEstimator.reset()
        personalOffsetSeconds = 0
        syncOverlayStore()
    }

    private func handleTransportEvent(_ event: WatchPartyTransportEvent) {
        switch event {
        case .snapshot(let snapshot, _, let explicitSeek):
            handleIncomingSnapshot(snapshot, forceExplicitSeek: explicitSeek)
        case .chatMessage(let message):
            chatStore.append(message, localMemberId: activeSnapshot?.localMemberId, isFromRemote: true)
        case .connectionStateChanged(let state):
            connectionState = state
            if state == .connected, phase == .reconnecting {
                phase = activeSnapshot?.playbackState == .playing ? .playing : .waitingMedia
            }
        case .error(let message):
            lastError = message
        case .roomEnded(let reason):
            lastError = reason
            phase = .ended
            Task { [weak self] in
                await self?.teardownCurrentSession(notifyRemote: false)
            }
        case .clockSync(let clientSendMs, let serverNowMs, let clientReceiveMs):
            clockEstimator.recordSample(clientSendMs: clientSendMs, serverNowMs: serverNowMs, clientReceiveMs: clientReceiveMs)
            telemetryStore.estimatedRttMs = Int(clockEstimator.estimatedRttMs.rounded())
            telemetryStore.clockOffsetMs = Int(clockEstimator.clockOffsetMs.rounded())
        case .staleEpoch:
            // Our last mutation was rejected as stale; the relay also pushes a fresh snapshot
            // alongside this, which will resync us on the next `.snapshot` event.
            break
        case .closed(let code, let reason):
            lastError = localizedCloseReason(for: code, fallback: reason)
            phase = (code == .roomEnded || code == .kicked) ? .ended : .error
            Task { [weak self] in
                await self?.teardownCurrentSession(notifyRemote: false)
            }
        }
    }

    private func localizedCloseReason(for code: WatchPartyCloseCode, fallback: String) -> String {
        let key: String
        switch code {
        case .roomEnded: key = "watchparty.error.room_ended"
        case .kicked: key = "watchparty.error.kicked"
        case .roomNotFound: key = "watchparty.error.room_not_found"
        case .roomLockedOrFull: key = "watchparty.error.room_locked_or_full"
        case .replaced: key = "watchparty.error.replaced"
        case .unauthorized: key = "watchparty.error.kicked"
        }
        return L10n.t(key, fallback)
    }

    private func handleIncomingSnapshot(_ snapshot: WatchPartyRoomSnapshot, forceExplicitSeek: Bool) {
        let nowMs = currentNowMs()
        let accept = syncEngine.shouldAcceptRemoteUpdate(
            remoteEpoch: Int64(snapshot.epoch),
            remoteUpdatedAtMs: nowMs,
            senderId: nil,
            localMemberId: snapshot.localMemberId
        )

        let previousEpoch = activeSnapshot?.epoch
        let isNewEpoch = syncEngine.consumeEpochIfNew(snapshot.epoch)
        activeSnapshot = snapshot
        lastSnapshotReceivedUptime = ProcessInfo.processInfo.systemUptime
        updatePhase(for: snapshot)
        syncOverlayStore()

        if !snapshot.recentChat.isEmpty {
            chatStore.mergeRecent(snapshot.recentChat)
        }

        if let media = snapshot.media,
           (isNewEpoch || previousEpoch == nil || media != lastHandledMediaDescriptor),
           accept || isNewEpoch {
            if media != lastHandledMediaDescriptor {
                lastHandledMediaDescriptor = media
                requestAutoResolve(for: media)
            }
        }

        guard accept else { return }
        reconcileAgainstSnapshot(snapshot, explicitSeek: forceExplicitSeek || isNewEpoch)
    }

    private func updatePhase(for snapshot: WatchPartyRoomSnapshot) {
        guard phase != .reconnecting || connectionState == .connected else { return }
        if snapshot.playbackState == .buffering {
            phase = .buffering
        } else if snapshot.media == nil {
            phase = .waitingMedia
        } else {
            phase = (snapshot.playbackState == .playing) ? .playing : .waitingMedia
        }
    }

    private func requestAutoResolve(for media: WatchPartyMediaDescriptor) {
        // Never fire both resolution paths: a player already driving this room resolves via its
        // own companion (which falls back to `resolveAcrossServersAndAutoLaunch` itself if the
        // active server can't match); otherwise go straight to the cross-server/offline resolver.
        if isPlayerDriverBound, onRequestResolveMedia != nil {
            onRequestResolveMedia?(media)
        } else {
            resolveAcrossServersAndAutoLaunch(media)
        }
    }

    private func reconcileAgainstSnapshot(_ snapshot: WatchPartyRoomSnapshot, explicitSeek: Bool) {
        guard !isApplyingRemoteState else { return }

        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - lastSnapshotReceivedUptime)
        let targetPosition = snapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: elapsed)
        let targetIsPlaying = (snapshot.playbackState == .playing)
        let nowWallMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let nowMonotonicMs = currentNowMs()

        let actions = syncEngine.reconcile(
            localPosition: lastKnownPosition,
            localPaused: !lastKnownIsPlaying,
            localRate: lastKnownRate,
            remotePosition: targetPosition,
            remoteRate: snapshot.playbackRate,
            remoteState: snapshot.playbackState,
            remoteUpdatedAtMs: nowWallMs,
            remoteEpoch: Int64(snapshot.epoch),
            localMemberId: snapshot.localMemberId,
            isHost: snapshot.isHost,
            nowMonotonicMs: nowMonotonicMs,
            nowWallMs: nowWallMs,
            clockOffsetMs: clockEstimator.clockOffsetMs,
            estimatedRttMs: clockEstimator.estimatedRttMs,
            personalOffsetSeconds: personalOffsetSeconds,
            forceSeek: explicitSeek
        )

        telemetryStore.localDriftMs = Int((actions.effectiveDriftSeconds * 1000.0).rounded())
        guard !actions.isEmpty else { return }
        applyRemoteActions(actions, media: nil)
    }

    private func applyRemoteActions(_ actions: WatchPartySyncActions, media: WatchPartyMediaDescriptor?) {
        isApplyingRemoteState = true
        defer { isApplyingRemoteState = false }
        onApplyRemoteActions?(actions, media)
    }

    /// Keeps `overlayStore` in lockstep with buffering/host/toast state derived from
    /// `activeSnapshot`, only writing `@Published` properties that actually changed.
    func syncOverlayStore() {
        let names = bufferingMemberNames
        let barrierActive = !names.isEmpty && (activeSnapshot?.pauseOnMemberBuffering ?? false)
        let canResume = activeSnapshot?.isHost ?? false
        let toast = activeToastText

        if overlayStore.isBufferingBarrierActive != barrierActive {
            overlayStore.isBufferingBarrierActive = barrierActive
        }
        if overlayStore.bufferingMemberNames != names {
            overlayStore.bufferingMemberNames = names
        }
        if overlayStore.canForceResumeBuffering != canResume {
            overlayStore.canForceResumeBuffering = canResume
        }
        if overlayStore.activeToastText != toast {
            overlayStore.activeToastText = toast
        }
    }

    private func recordLocalMutation() {
        localLastMutationMs = currentNowMs()
    }

    private func currentNowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    private func normalizedDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            WatchPartySettings.displayName = trimmed
            return trimmed
        }
        return WatchPartySettings.resolveDisplayName(
            savedName: WatchPartySettings.displayName,
            serverUsername: boundAppState?.activeServer?.username,
            guestFallback: L10n.t("watchparty.settings.guest_fallback", "访客")
        )
    }
}
