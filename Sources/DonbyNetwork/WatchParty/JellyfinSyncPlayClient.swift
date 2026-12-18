import Foundation
import DonbyCore

public actor JellyfinSyncPlayClient: WatchPartyTransport {
    public nonisolated let events: AsyncStream<WatchPartyTransportEvent>

    private let eventContinuation: AsyncStream<WatchPartyTransportEvent>.Continuation
    private let server: EmbyServerConfig
    private let deviceId: String
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var connectionState: WatchPartyConnectionState = .disconnected
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var isManualDisconnect: Bool = false

    // Local SyncPlay group state synthesized into WatchPartyRoomSnapshot
    private var currentGroupId: String = ""
    private var currentGroupName: String = ""
    private var currentPlaylistItemId: String = "00000000-0000-0000-0000-000000000000"
    private var participants: [String] = []
    private var currentMedia: WatchPartyMediaDescriptor?
    private var playbackState: WatchPartyPlaybackState = .paused
    private var positionSeconds: Double = 0
    private var playbackRate: Double = 1.0
    private var epoch: Int = 0

    private static let heartbeatIntervalNanoseconds: UInt64 = 30_000_000_000
    private static let maxReconnectBackoffSeconds: Double = 30.0
    private static let maxReconnectAttempts: Int = 8
    private static let ticksPerSecond: Double = 10_000_000.0

    public static func isJellyfinServer(productName: String?) -> Bool {
        guard let productName else { return false }
        return productName.lowercased().contains("jellyfin")
    }

    /// Actor-isolated per-server detection cache so repeated lookups (e.g. from the lobby
    /// or backend-selection UI) don't re-hit the network every time.
    private actor ServerDetectionCache {
        static let shared = ServerDetectionCache()
        private var results: [UUID: Bool] = [:]

        func cached(for id: UUID) -> Bool? { results[id] }
        func store(_ value: Bool, for id: UUID) { results[id] = value }
    }

    /// Queries `/System/Info/Public` (short timeout, no auth required) to determine whether
    /// the given server is actually Jellyfin, caching the result per server id. Used to gate
    /// native SyncPlay selection so it's never offered/forced against a non-Jellyfin (Emby) server.
    public static func detectIsJellyfinServer(server: EmbyServerConfig) async -> Bool {
        if let cached = await ServerDetectionCache.shared.cached(for: server.id) {
            return cached
        }
        let detected = await Self.queryIsJellyfinServer(server: server)
        await ServerDetectionCache.shared.store(detected, for: server.id)
        return detected
    }

    private static func queryIsJellyfinServer(server: EmbyServerConfig) async -> Bool {
        let base = ServerLineInfo.normalizeBaseURL(server.activeBaseURL)
        guard let url = URL(string: base + "/System/Info/Public") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(EmbyClient.shared.standardUserAgent, forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        let detectionSession = URLSession(configuration: config)
        do {
            let (data, response) = try await detectionSession.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return false
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            let productName = (json["ProductName"] as? String) ?? (json["productName"] as? String)
            return isJellyfinServer(productName: productName)
        } catch {
            return false
        }
    }

    public init(
        server: EmbyServerConfig,
        deviceId: String = EmbyClient.shared.deviceId,
        session: URLSession? = nil
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: WatchPartyTransportEvent.self)
        self.events = stream
        self.eventContinuation = continuation
        self.server = server
        self.deviceId = deviceId
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: config)
        }
    }

    deinit {
        receiveTask?.cancel()
        heartbeatTask?.cancel()
        reconnectTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        eventContinuation.finish()
    }

    // MARK: - Jellyfin SyncPlay Group APIs

    public func listGroups() async throws -> [JellyfinSyncPlayGroupSummary] {
        let req = try buildRequest(path: "/SyncPlay/List", method: "GET")
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
        return try decoder.decode([JellyfinSyncPlayGroupSummary].self, from: data)
    }

    public func createGroup(name: String) async throws {
        struct NewGroupBody: Encodable {
            let GroupName: String
        }
        isManualDisconnect = false
        ensureWebSocketConnected()
        let body = try encoder.encode(NewGroupBody(GroupName: name))
        let req = try buildRequest(path: "/SyncPlay/New", method: "POST", bodyData: body)
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
        currentGroupName = name
        do {
            let summary = try decoder.decode(JellyfinSyncPlayGroupSummary.self, from: data)
            applyGroupSummary(summary)
        } catch {
            DonbyLogger.shared.log(
                "Jellyfin SyncPlay: failed to parse group summary after create: \(error.localizedDescription)",
                level: .warning,
                subsystem: "WatchParty"
            )
            eventContinuation.yield(.error("Jellyfin SyncPlay: created group but failed to parse its state: \(error.localizedDescription)"))
            throw WatchPartyTransportError.decodingError("createGroup response: \(error.localizedDescription)")
        }
    }

    public func joinGroup(groupId: String) async throws {
        struct JoinGroupBody: Encodable {
            let GroupId: String
        }
        isManualDisconnect = false
        ensureWebSocketConnected()
        let body = try encoder.encode(JoinGroupBody(GroupId: groupId))
        let req = try buildRequest(path: "/SyncPlay/Join", method: "POST", bodyData: body)
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
        currentGroupId = groupId
    }

    public func setNewQueue(itemIds: [String], startPositionTicks: Int64 = 0) async throws {
        struct SetNewQueueBody: Encodable {
            let PlayingQueue: [String]
            let PlayingItemPosition: Int
            let StartPositionTicks: Int64
        }
        let body = try encoder.encode(
            SetNewQueueBody(
                PlayingQueue: itemIds,
                PlayingItemPosition: 0,
                StartPositionTicks: max(0, startPositionTicks)
            )
        )
        let req = try buildRequest(path: "/SyncPlay/SetNewQueue", method: "POST", bodyData: body)
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
    }

    // MARK: - WatchPartyTransport Conformance

    public func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?
    ) async throws {
        if let playbackRate, playbackRate.isFinite, playbackRate > 0 {
            self.playbackRate = playbackRate
        }
        if let positionSeconds, positionSeconds.isFinite, positionSeconds >= 0 {
            self.positionSeconds = positionSeconds
        }
        if let media {
            self.currentMedia = media
        }

        let positionTicks = Int64(max(0, (positionSeconds ?? self.positionSeconds) * Self.ticksPerSecond).rounded())
        let normalizedAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch normalizedAction {
        case "play", "unpause":
            try await postEmpty(path: "/SyncPlay/Unpause")
        case "pause":
            try await postEmpty(path: "/SyncPlay/Pause")
        case "seek":
            struct SeekBody: Encodable {
                let PositionTicks: Int64
            }
            let body = try encoder.encode(SeekBody(PositionTicks: positionTicks))
            try await postJSON(path: "/SyncPlay/Seek", body: body)
        case "buffering":
            try await sendBufferingState(isBuffering: true, positionTicks: positionTicks)
        case "ready":
            try await sendBufferingState(isBuffering: false, positionTicks: positionTicks)
        case "setmedia":
            if let itemId = media?.itemId, !itemId.isEmpty {
                try await setNewQueue(itemIds: [itemId], startPositionTicks: positionTicks)
            }
        default:
            if let isBuffering {
                try await sendBufferingState(isBuffering: isBuffering, positionTicks: positionTicks)
            }
        }
    }

    public func sendChat(_ text: String) async throws {
        throw WatchPartyTransportError.unsupportedOperation("Jellyfin SyncPlay does not support native chat")
    }

    public func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?
    ) async throws {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "leave" {
            await leaveRoom()
            return
        }
        throw WatchPartyTransportError.unsupportedOperation(
            "Jellyfin SyncPlay does not support room control action: \(action)"
        )
    }

    public func leaveRoom() async {
        do {
            try await postEmpty(path: "/SyncPlay/Leave")
        } catch {
            DonbyLogger.shared.log(
                "Jellyfin SyncPlay: leave request failed, resetting local state anyway: \(error.localizedDescription)",
                level: .warning,
                subsystem: "WatchParty"
            )
            eventContinuation.yield(.error("Jellyfin SyncPlay: leave request failed (local state reset locally): \(error.localizedDescription)"))
        }
        currentGroupId = ""
        currentGroupName = ""
        participants = []
        await disconnect()
    }

    public func endRoom() async {
        await leaveRoom()
    }

    public func disconnect() async {
        isManualDisconnect = true
        teardownSocketOnly()
        reconnectAttempt = 0
        setConnectionState(.disconnected)
    }

    // MARK: - Jellyfin WebSocket

    private func ensureWebSocketConnected() {
        if webSocketTask != nil && (connectionState == .connected || connectionState == .connecting) {
            return
        }
        openWebSocket()
    }

    private func openWebSocket() {
        guard let wsURL = buildWebSocketURL() else {
            eventContinuation.yield(.error("Invalid Jellyfin SyncPlay WebSocket URL"))
            setConnectionState(.disconnected)
            return
        }

        teardownSocketOnly()
        setConnectionState(reconnectAttempt > 0 ? .reconnecting : .connecting)

        var req = URLRequest(url: wsURL)
        let authHeader = EmbyClient.shared.buildAuthorizationHeader(userId: server.userId, token: server.accessToken)
        req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        if !server.accessToken.isEmpty {
            req.setValue(server.accessToken, forHTTPHeaderField: "X-Emby-Token")
        }

        let task = session.webSocketTask(with: req)
        self.webSocketTask = task
        task.resume()

        startReceiveLoop(for: task)
        startHeartbeatLoop(for: task)

        Task { [weak self] in
            guard let self else { return }
            do {
                try await task.send(.string(#"{"MessageType":"KeepAlive"}"#))
                await self.markConnectedIfCurrent(task)
            } catch {
                // Receive loop handles reconnect.
            }
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    await self.markConnectedIfCurrent(task)
                    await self.handleWebSocketMessage(message)
                } catch {
                    guard let self else { return }
                    await self.handleSocketFailure(error, from: task)
                    return
                }
            }
        }
    }

    private func startHeartbeatLoop(for task: URLSessionWebSocketTask) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.heartbeatIntervalNanoseconds)
                guard !Task.isCancelled else { return }
                do {
                    try await task.send(.string(#"{"MessageType":"KeepAlive"}"#))
                } catch {
                    guard let self else { return }
                    await self.handleSocketFailure(error, from: task)
                    return
                }
            }
        }
    }

    private func markConnectedIfCurrent(_ task: URLSessionWebSocketTask) {
        guard webSocketTask === task else { return }
        reconnectAttempt = 0
        setConnectionState(.connected)
    }

    private func handleSocketFailure(_ error: Error, from task: URLSessionWebSocketTask) {
        guard webSocketTask === task else { return }
        teardownSocketOnly()

        if isManualDisconnect {
            setConnectionState(.disconnected)
            return
        }

        guard reconnectAttempt < Self.maxReconnectAttempts else {
            DonbyLogger.shared.log(
                "Jellyfin SyncPlay WebSocket: giving up after \(Self.maxReconnectAttempts) reconnect attempts (\(error.localizedDescription))",
                level: .error,
                subsystem: "WatchParty"
            )
            eventContinuation.yield(.error("Jellyfin SyncPlay: lost connection after \(Self.maxReconnectAttempts) reconnect attempts"))
            reconnectAttempt = 0
            setConnectionState(.disconnected)
            return
        }

        let delaySeconds = min(Self.maxReconnectBackoffSeconds, pow(2.0, Double(reconnectAttempt)))
        reconnectAttempt += 1
        setConnectionState(.reconnecting)

        DonbyLogger.shared.log(
            "Jellyfin SyncPlay WebSocket disconnected (\(error.localizedDescription)); reconnecting in \(Int(delaySeconds))s (attempt \(reconnectAttempt)/\(Self.maxReconnectAttempts))",
            level: .warning,
            subsystem: "WatchParty"
        )

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            let nanos = UInt64(delaySeconds * 1_000_000_000.0)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            await self.attemptReconnectIfNeeded()
        }
    }

    private func attemptReconnectIfNeeded() {
        guard !isManualDisconnect else { return }
        openWebSocket()
        guard !currentGroupId.isEmpty else { return }
        let groupIdToRejoin = currentGroupId
        Task { [weak self] in
            guard let self else { return }
            await self.rejoinGroupAfterReconnect(groupId: groupIdToRejoin)
        }
    }

    /// After the WebSocket reconnects, the server-side SyncPlay session binding is not
    /// guaranteed to have survived — explicitly re-POST /SyncPlay/Join and refresh group
    /// state instead of assuming the prior group membership is still intact.
    private func rejoinGroupAfterReconnect(groupId: String) async {
        do {
            struct JoinGroupBody: Encodable {
                let GroupId: String
            }
            let body = try encoder.encode(JoinGroupBody(GroupId: groupId))
            let req = try buildRequest(path: "/SyncPlay/Join", method: "POST", bodyData: body)
            let (data, response) = try await session.data(for: req)
            try Self.validateHTTPResponse(response, data: data)
            currentGroupId = groupId
            if let groups = try? await listGroups(), let match = groups.first(where: { $0.id == groupId }) {
                applyGroupSummary(match)
            } else {
                epoch += 1
                emitSnapshot(relayElapsedMs: 0, explicitSeek: false)
            }
        } catch {
            DonbyLogger.shared.log(
                "Jellyfin SyncPlay: failed to re-join group \(groupId) after reconnect: \(error.localizedDescription)",
                level: .warning,
                subsystem: "WatchParty"
            )
            eventContinuation.yield(.error("Jellyfin SyncPlay: failed to resume group session after reconnect: \(error.localizedDescription)"))
        }
    }

    private func teardownSocketOnly() {
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
    }

    private func setConnectionState(_ next: WatchPartyConnectionState) {
        guard connectionState != next else { return }
        connectionState = next
        eventContinuation.yield(.connectionStateChanged(next))
    }

    // MARK: - Jellyfin Message Parsing

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text):
            guard let raw = text.data(using: .utf8) else { return }
            data = raw
        case .data(let raw):
            data = raw
        @unknown default:
            return
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messageType = json["MessageType"] as? String else {
            return
        }

        switch messageType {
        case "ForceKeepAlive":
            if let task = webSocketTask {
                Task { try? await task.send(.string(#"{"MessageType":"KeepAlive"}"#)) }
            }

        case "SyncPlayCommand":
            if let payload = json["Data"] as? [String: Any] {
                handleSyncPlayCommand(payload)
            }

        case "SyncPlayGroupUpdate":
            if let payload = json["Data"] as? [String: Any] {
                handleSyncPlayGroupUpdate(payload)
            }

        default:
            break
        }
    }

    private func handleSyncPlayCommand(_ data: [String: Any]) {
        if let groupId = data["GroupId"] as? String, !groupId.isEmpty {
            currentGroupId = groupId
        }
        guard let command = data["Command"] as? String else { return }

        if let ticks = Self.extractInt64(data["PositionTicks"]) {
            positionSeconds = Double(ticks) / Self.ticksPerSecond
        }

        var explicitSeek = false
        switch command.lowercased() {
        case "play", "unpause":
            playbackState = .playing
        case "pause", "stop":
            playbackState = .paused
        case "seek":
            explicitSeek = true
        default:
            break
        }

        let relayElapsedMs = Self.computeElapsedMs(
            whenISO: data["When"] as? String,
            emittedAtISO: data["EmittedAt"] as? String
        )
        epoch += 1
        emitSnapshot(relayElapsedMs: relayElapsedMs, explicitSeek: explicitSeek)
    }

    private func handleSyncPlayGroupUpdate(_ data: [String: Any]) {
        if let groupId = data["GroupId"] as? String, !groupId.isEmpty {
            currentGroupId = groupId
        }
        guard let updateType = data["Type"] as? String else { return }
        let inner = data["Data"]

        switch updateType {
        case "GroupJoined":
            if let dict = inner as? [String: Any] {
                if let gid = dict["GroupId"] as? String, !gid.isEmpty {
                    currentGroupId = gid
                }
                if let name = dict["GroupName"] as? String {
                    currentGroupName = name
                }
                if let list = dict["Participants"] as? [String] {
                    participants = list
                }
                if let state = dict["State"] as? String {
                    playbackState = Self.mapJellyfinState(state)
                }
            }
            epoch += 1
            emitSnapshot(relayElapsedMs: 0, explicitSeek: false)

        case "UserJoined":
            if let username = inner as? String, !username.isEmpty, !participants.contains(username) {
                participants.append(username)
            }
            epoch += 1
            emitSnapshot(relayElapsedMs: 0, explicitSeek: false)

        case "UserLeft":
            if let username = inner as? String {
                participants.removeAll { $0 == username }
            }
            epoch += 1
            emitSnapshot(relayElapsedMs: 0, explicitSeek: false)

        case "PlayQueue":
            if let dict = inner as? [String: Any] {
                if let ticks = Self.extractInt64(dict["StartPositionTicks"]) {
                    positionSeconds = Double(ticks) / Self.ticksPerSecond
                }
                if let isPlaying = dict["IsPlaying"] as? Bool {
                    playbackState = isPlaying ? .playing : .paused
                }
                let playingIndex = (dict["PlayingItemIndex"] as? Int) ?? 0
                if let playlist = dict["Playlist"] as? [[String: Any]],
                   playingIndex >= 0, playingIndex < playlist.count {
                    let entry = playlist[playingIndex]
                    if let playlistItemId = entry["PlaylistItemId"] as? String, !playlistItemId.isEmpty {
                        currentPlaylistItemId = playlistItemId
                    }
                    if let itemId = entry["ItemId"] as? String, !itemId.isEmpty {
                        currentMedia = WatchPartyMediaDescriptor(
                            serverFingerprint: WatchPartyMediaDescriptor.normalizeServerFingerprint(server.activeBaseURL),
                            itemId: itemId,
                            title: currentMedia?.title ?? currentGroupName
                        )
                    }
                }
            }
            epoch += 1
            emitSnapshot(relayElapsedMs: 0, explicitSeek: false)

        case "StateUpdate":
            if let dict = inner as? [String: Any], let state = dict["State"] as? String {
                playbackState = Self.mapJellyfinState(state)
            }
            epoch += 1
            emitSnapshot(relayElapsedMs: 0, explicitSeek: false)

        case "GroupLeft", "NotInGroup":
            currentGroupId = ""
            participants = []
            eventContinuation.yield(.roomEnded(reason: "Left Jellyfin SyncPlay group"))

        default:
            break
        }
    }

    private func applyGroupSummary(_ summary: JellyfinSyncPlayGroupSummary) {
        currentGroupId = summary.id
        currentGroupName = summary.name
        participants = summary.participants
        playbackState = Self.mapJellyfinState(summary.state)
        epoch += 1
        emitSnapshot(relayElapsedMs: 0, explicitSeek: false)
    }

    private func emitSnapshot(relayElapsedMs: Int64, explicitSeek: Bool) {
        let localName = server.username.isEmpty ? server.userId : server.username
        let effectiveParticipants = participants.isEmpty ? [localName] : participants
        let hostId = effectiveParticipants.first ?? localName

        let members: [WatchPartyMember] = effectiveParticipants.map { name in
            WatchPartyMember(
                id: name,
                displayName: name,
                role: name == hostId ? .host : .member,
                isBuffering: playbackState == .buffering,
                positionSeconds: positionSeconds,
                driftMs: 0,
                isConnected: true
            )
        }

        let snapshot = WatchPartyRoomSnapshot(
            roomCode: currentGroupId,
            inviteCode: currentGroupId,
            backend: .jellyfinSyncPlay,
            controlMode: .shared,
            isLocked: false,
            hostMemberId: hostId,
            localMemberId: localName,
            epoch: epoch,
            media: currentMedia,
            playbackState: playbackState,
            positionSeconds: positionSeconds,
            playbackRate: playbackRate,
            playbackAgeMs: max(0, relayElapsedMs),
            pauseOnMemberBuffering: true,
            members: members,
            recentChat: []
        )

        eventContinuation.yield(
            .snapshot(snapshot, relayElapsedMs: relayElapsedMs, explicitSeek: explicitSeek)
        )
    }

    // MARK: - HTTP & Formatting Helpers

    private func sendBufferingState(isBuffering: Bool, positionTicks: Int64) async throws {
        struct BufferingBody: Encodable {
            let When: String
            let PositionTicks: Int64
            let IsPlaying: Bool
            let PlaylistItemId: String
        }
        let nowISO = Self.currentISO8601String()
        let body = try encoder.encode(
            BufferingBody(
                When: nowISO,
                PositionTicks: positionTicks,
                IsPlaying: !isBuffering && playbackState == .playing,
                PlaylistItemId: currentPlaylistItemId
            )
        )
        let path = isBuffering ? "/SyncPlay/Buffering" : "/SyncPlay/Ready"
        try await postJSON(path: path, body: body)
    }

    private func postEmpty(path: String) async throws {
        let req = try buildRequest(path: path, method: "POST")
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
    }

    private func postJSON(path: String, body: Data) async throws {
        let req = try buildRequest(path: path, method: "POST", bodyData: body)
        let (data, response) = try await session.data(for: req)
        try Self.validateHTTPResponse(response, data: data)
    }

    private func buildRequest(path: String, method: String, bodyData: Data? = nil) throws -> URLRequest {
        let base = ServerLineInfo.normalizeBaseURL(server.activeBaseURL)
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        let fullURL = base + cleanPath
        guard let url = URL(string: fullURL) else {
            throw WatchPartyTransportError.invalidURL(fullURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(EmbyClient.shared.standardUserAgent, forHTTPHeaderField: "User-Agent")
        let authHeader = EmbyClient.shared.buildAuthorizationHeader(userId: server.userId, token: server.accessToken)
        req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        if !server.accessToken.isEmpty {
            req.setValue(server.accessToken, forHTTPHeaderField: "X-Emby-Token")
        }
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func buildWebSocketURL() -> URL? {
        let base = ServerLineInfo.normalizeBaseURL(server.activeBaseURL)
        guard var components = URLComponents(string: base) else { return nil }
        switch components.scheme?.lowercased() {
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        case "wss", "ws":
            break
        default:
            return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/socket"
        components.queryItems = [
            URLQueryItem(name: "api_key", value: server.accessToken),
            URLQueryItem(name: "deviceId", value: deviceId)
        ]
        return components.url
    }

    private static func validateHTTPResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw WatchPartyTransportError.httpError(statusCode: http.statusCode, message: message)
        }
    }

    private static func mapJellyfinState(_ raw: String) -> WatchPartyPlaybackState {
        switch raw.lowercased() {
        case "playing":
            return .playing
        case "waiting", "buffering":
            return .buffering
        default:
            return .paused
        }
    }

    private static func extractInt64(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? NSNumber { return v.int64Value }
        if let s = raw as? String { return Int64(s) }
        return nil
    }

    private static func currentISO8601String() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: raw) {
            return date
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: raw)
    }

    private static func computeElapsedMs(whenISO: String?, emittedAtISO: String?) -> Int64 {
        let reference = parseISO8601Date(whenISO) ?? parseISO8601Date(emittedAtISO)
        guard let reference else { return 0 }
        let deltaMs = Date().timeIntervalSince(reference) * 1000.0
        return Int64(deltaMs.rounded())
    }
}
