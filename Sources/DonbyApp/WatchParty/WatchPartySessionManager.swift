import Foundation
import Combine
import DonbyCore
import DonbyNetwork

@MainActor
public final class WatchPartySessionManager: ObservableObject {
    public static let shared = WatchPartySessionManager()

    @Published public private(set) var activeSnapshot: WatchPartyRoomSnapshot?
    @Published public private(set) var connectionState: WatchPartyConnectionState = .disconnected
    @Published public private(set) var chatMessages: [WatchPartyChatMessage] = []
    @Published public private(set) var unreadChatCount: Int = 0
    @Published public var personalOffsetSeconds: Double = 0
    @Published public var lastError: String?
    @Published public private(set) var isBusy: Bool = false
    @Published public var pendingManualMatch: WatchPartyMediaDescriptor?
    @Published public private(set) var jellyfinGroups: [JellyfinSyncPlayGroupSummary] = []
    @Published public private(set) var localDriftMs: Int = 0

    public var isInRoom: Bool { activeSnapshot != nil }

    public var onApplyRemoteActions: ((WatchPartySyncActions, WatchPartyMediaDescriptor?) -> Void)?
    public var onRequestResolveMedia: ((WatchPartyMediaDescriptor) -> Void)?
    public var isApplyingRemoteState: Bool = false

    private var transport: (any WatchPartyTransport)?
    private var eventTask: Task<Void, Never>?
    private var syncEngine = WatchPartySyncEngine()
    private var localLastMutationMs: Int64?
    private var lastSnapshotReceivedUptime: TimeInterval = 0
    private var lastHeartbeatUptime: TimeInterval = 0
    private var lastReportedBuffering: Bool = false
    private var lastKnownPosition: Double = 0
    private var lastKnownRate: Double = 1.0
    private var lastKnownIsPlaying: Bool = false
    private var lastKnownIsBuffering: Bool = false
    private var lastHandledMediaDescriptor: WatchPartyMediaDescriptor?

    private init() {}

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

        await teardownCurrentSession(notifyRemote: true)

        let resolvedName = normalizedDisplayName(displayName)
        let relayURL = WatchPartySettings.effectiveRelayURL
        let client = WatchPartyRelayClient()

        do {
            connectionState = .connecting
            let snapshot = try await client.createRoom(
                relayURL: relayURL,
                displayName: resolvedName,
                controlMode: controlMode,
                pauseOnMemberBuffering: pauseOnBuffering,
                media: media
            )
            attachTransport(client, initialSnapshot: snapshot)
            return true
        } catch {
            connectionState = .disconnected
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty createUniversalRoom failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    @discardableResult
    public func joinUniversalRoom(inviteCode: String, displayName: String) async -> Bool {
        guard !isBusy else { return false }
        guard let parsed = WatchPartyInviteParser.parse(inviteCode) else {
            lastError = L10n.t("watch_party.error.invalid_invite", "邀请码格式无效")
            return false
        }

        isBusy = true
        lastError = nil
        defer { isBusy = false }

        await teardownCurrentSession(notifyRemote: true)

        let resolvedName = normalizedDisplayName(displayName)
        let relayURL = WatchPartySettings.effectiveRelayURL
        let client = WatchPartyRelayClient()

        do {
            connectionState = .connecting
            let snapshot = try await client.joinRoom(
                relayURL: relayURL,
                inviteCode: "\(parsed.roomCode):\(parsed.joinToken)",
                displayName: resolvedName
            )
            attachTransport(client, initialSnapshot: snapshot)
            return true
        } catch {
            connectionState = .disconnected
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty joinUniversalRoom failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    // MARK: - Room Lifecycle (Jellyfin SyncPlay)

    public func listJellyfinGroups(
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String
    ) async {
        do {
            let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)
            let groups = try await client.listGroups()
            self.jellyfinGroups = groups
        } catch {
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty listJellyfinGroups failed: \(error.localizedDescription)", level: .warning, subsystem: "WatchParty")
        }
    }

    @discardableResult
    public func createJellyfinGroup(
        name: String,
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String,
        item: EmbyItem? = nil
    ) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        await teardownCurrentSession(notifyRemote: true)

        let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)

        do {
            connectionState = .connecting
            try await client.createGroup(name: name)
            if let item {
                try? await client.setNewQueue(itemIds: [item.id], startPositionTicks: 0)
            }
            let initialSnapshot = WatchPartyRoomSnapshot(
                roomCode: name,
                inviteCode: name,
                backend: .jellyfinSyncPlay,
                controlMode: .shared,
                hostMemberId: userId,
                localMemberId: userId,
                media: item.map { WatchPartyMediaMatcher.makeDescriptor(from: $0, serverURL: server.mainLineURL) }
            )
            attachTransport(client, initialSnapshot: initialSnapshot)
            return true
        } catch {
            connectionState = .disconnected
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty createJellyfinGroup failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    @discardableResult
    public func joinJellyfinGroup(
        groupId: String,
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String
    ) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        await teardownCurrentSession(notifyRemote: true)

        let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)

        do {
            connectionState = .connecting
            try await client.joinGroup(groupId: groupId)
            let initialSnapshot = WatchPartyRoomSnapshot(
                roomCode: groupId,
                inviteCode: groupId,
                backend: .jellyfinSyncPlay,
                controlMode: .shared,
                hostMemberId: groupId,
                localMemberId: userId
            )
            attachTransport(client, initialSnapshot: initialSnapshot)
            return true
        } catch {
            connectionState = .disconnected
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty joinJellyfinGroup failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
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
            lastError = error.localizedDescription
        }
    }

    public func markChatRead() {
        unreadChatCount = 0
    }

    public func setPersonalOffset(_ seconds: Double) {
        syncEngine.setPersonalOffset(seconds)
        personalOffsetSeconds = syncEngine.personalOffsetSeconds
        forceResync()
    }

    public func setControlMode(_ mode: WatchPartyControlMode) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setControlMode", controlMode: mode, locked: nil, targetMemberId: nil, pauseOnMemberBuffering: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func setLocked(_ locked: Bool) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setLocked", controlMode: nil, locked: locked, targetMemberId: nil, pauseOnMemberBuffering: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func kickMember(_ memberId: String) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "kick", controlMode: nil, locked: nil, targetMemberId: memberId, pauseOnMemberBuffering: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func transferHost(to memberId: String) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "transferHost", controlMode: nil, locked: nil, targetMemberId: memberId, pauseOnMemberBuffering: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func setPauseOnBuffering(_ enabled: Bool) async {
        guard let snapshot = activeSnapshot, snapshot.isHost, let transport else { return }
        do {
            try await transport.sendRoomControl(action: "setPauseOnBuffering", controlMode: nil, locked: nil, targetMemberId: nil, pauseOnMemberBuffering: enabled)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func bindCurrentMedia(_ descriptor: WatchPartyMediaDescriptor) async {
        guard let snapshot = activeSnapshot, snapshot.canControlPlayback, let transport else { return }
        recordLocalMutation()
        lastHandledMediaDescriptor = descriptor
        pendingManualMatch = nil
        do {
            try await transport.sendPlaybackUpdate(action: "setMedia", positionSeconds: lastKnownPosition, playbackRate: lastKnownRate, media: descriptor, isBuffering: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func forceResync() {
        guard let snapshot = activeSnapshot else { return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - lastSnapshotReceivedUptime)
        let targetPosition = snapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: elapsed)
        let targetIsPlaying = (snapshot.playbackState == .playing)
        let nowMs = currentNowMs()

        let actions = syncEngine.reconcile(
            localPosition: lastKnownPosition,
            localRate: lastKnownRate,
            localIsPlaying: lastKnownIsPlaying,
            localIsBuffering: false,
            targetPosition: targetPosition,
            targetRate: snapshot.playbackRate,
            targetIsPlaying: targetIsPlaying,
            explicitSeek: true,
            nowMs: nowMs
        )
        localDriftMs = Int((actions.effectiveDriftSeconds * 1000.0).rounded())
        applyRemoteActions(actions, media: nil)
    }

    public func leaveOrEndRoom() async {
        await teardownCurrentSession(notifyRemote: true)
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
              snapshot.canControlPlayback,
              let transport else { return }

        recordLocalMutation()
        Task { [weak self] in
            do {
                try await transport.sendPlaybackUpdate(
                    action: isPlaying ? "play" : "pause",
                    positionSeconds: position,
                    playbackRate: self?.lastKnownRate,
                    media: nil,
                    isBuffering: false
                )
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
    }

    public func handleLocalSeek(position: Double) {
        lastKnownPosition = position
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback,
              let transport else { return }

        recordLocalMutation()
        Task { [weak self] in
            do {
                try await transport.sendPlaybackUpdate(
                    action: "seek",
                    positionSeconds: position,
                    playbackRate: self?.lastKnownRate,
                    media: nil,
                    isBuffering: nil
                )
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
    }

    public func handleLocalRateChanged(rate: Double) {
        lastKnownRate = rate
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback,
              let transport else { return }

        recordLocalMutation()
        Task { [weak self] in
            do {
                try await transport.sendPlaybackUpdate(
                    action: "rate",
                    positionSeconds: self?.lastKnownPosition,
                    playbackRate: rate,
                    media: nil,
                    isBuffering: nil
                )
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
    }

    public func handleLocalMediaChanged(descriptor: WatchPartyMediaDescriptor) {
        lastHandledMediaDescriptor = descriptor
        guard !isApplyingRemoteState,
              let snapshot = activeSnapshot,
              snapshot.canControlPlayback,
              let transport else { return }

        recordLocalMutation()
        Task { [weak self] in
            do {
                try await transport.sendPlaybackUpdate(
                    action: "setMedia",
                    positionSeconds: 0,
                    playbackRate: self?.lastKnownRate,
                    media: descriptor,
                    isBuffering: nil
                )
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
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

    // MARK: - Internal Transport & Reconciliation

    private func attachTransport(_ newTransport: any WatchPartyTransport, initialSnapshot: WatchPartyRoomSnapshot) {
        transport = newTransport
        syncEngine.reset()
        personalOffsetSeconds = 0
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
        }
    }

    private func teardownCurrentSession(notifyRemote: Bool) async {
        eventTask?.cancel()
        eventTask = nil

        if let existing = transport {
            transport = nil
            if notifyRemote {
                if activeSnapshot?.isHost == true {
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
        chatMessages = []
        unreadChatCount = 0
        pendingManualMatch = nil
        localDriftMs = 0
        localLastMutationMs = nil
        lastHandledMediaDescriptor = nil
        syncEngine.reset()
        personalOffsetSeconds = 0
    }

    private func handleTransportEvent(_ event: WatchPartyTransportEvent) {
        switch event {
        case .snapshot(let snapshot, _, let explicitSeek):
            handleIncomingSnapshot(snapshot, forceExplicitSeek: explicitSeek)
        case .chatMessage(let message):
            appendChatMessage(message)
        case .connectionStateChanged(let state):
            connectionState = state
        case .error(let message):
            lastError = message
        case .roomEnded(let reason):
            lastError = reason
            Task { [weak self] in
                await self?.teardownCurrentSession(notifyRemote: false)
            }
        }
    }

    private func handleIncomingSnapshot(_ snapshot: WatchPartyRoomSnapshot, forceExplicitSeek: Bool) {
        let nowMs = currentNowMs()
        let accept = syncEngine.shouldAcceptRemoteUpdate(
            incomingTimestampMs: nowMs,
            localLastMutationMs: localLastMutationMs,
            isHost: snapshot.isHost,
            controlMode: snapshot.controlMode
        )

        let previousEpoch = activeSnapshot?.epoch
        let isNewEpoch = syncEngine.consumeEpochIfNew(snapshot.epoch)
        activeSnapshot = snapshot
        lastSnapshotReceivedUptime = ProcessInfo.processInfo.systemUptime

        if !snapshot.recentChat.isEmpty {
            mergeRecentChat(snapshot.recentChat)
        }

        if let media = snapshot.media,
           (isNewEpoch || previousEpoch == nil || media != lastHandledMediaDescriptor) {
            if media != lastHandledMediaDescriptor {
                lastHandledMediaDescriptor = media
                onRequestResolveMedia?(media)
            }
        }

        guard accept else { return }
        reconcileAgainstSnapshot(snapshot, explicitSeek: forceExplicitSeek || isNewEpoch)
    }

    private func reconcileAgainstSnapshot(_ snapshot: WatchPartyRoomSnapshot, explicitSeek: Bool) {
        guard !isApplyingRemoteState else { return }

        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - lastSnapshotReceivedUptime)
        let targetPosition = snapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: elapsed)
        let targetIsPlaying = (snapshot.playbackState == .playing)
        let nowMs = currentNowMs()

        let actions = syncEngine.reconcile(
            localPosition: lastKnownPosition,
            localRate: lastKnownRate,
            localIsPlaying: lastKnownIsPlaying,
            localIsBuffering: lastKnownIsBuffering,
            targetPosition: targetPosition,
            targetRate: snapshot.playbackRate,
            targetIsPlaying: targetIsPlaying,
            explicitSeek: explicitSeek,
            nowMs: nowMs
        )

        localDriftMs = Int((actions.effectiveDriftSeconds * 1000.0).rounded())
        guard !actions.isEmpty else { return }
        applyRemoteActions(actions, media: nil)
    }

    private func applyRemoteActions(_ actions: WatchPartySyncActions, media: WatchPartyMediaDescriptor?) {
        isApplyingRemoteState = true
        defer { isApplyingRemoteState = false }
        onApplyRemoteActions?(actions, media)
    }

    private func appendChatMessage(_ message: WatchPartyChatMessage) {
        guard !chatMessages.contains(where: { $0.id == message.id }) else { return }
        chatMessages.append(message)
        if chatMessages.count > 200 {
            chatMessages.removeFirst(chatMessages.count - 200)
        }
        if message.senderId != activeSnapshot?.localMemberId {
            unreadChatCount += 1
        }
    }

    private func mergeRecentChat(_ messages: [WatchPartyChatMessage]) {
        for message in messages {
            if !chatMessages.contains(where: { $0.id == message.id }) {
                chatMessages.append(message)
            }
        }
        if chatMessages.count > 200 {
            chatMessages.removeFirst(chatMessages.count - 200)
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
        if let saved = WatchPartySettings.displayName, !saved.isEmpty {
            return saved
        }
        return Host.current().localizedName ?? "Donby"
    }
}
