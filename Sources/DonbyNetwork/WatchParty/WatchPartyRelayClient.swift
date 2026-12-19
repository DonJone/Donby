import Foundation
import DonbyCore

public actor WatchPartyRelayClient: WatchPartyTransport {
    public nonisolated let events: AsyncStream<WatchPartyTransportEvent>

    private let eventContinuation: AsyncStream<WatchPartyTransportEvent>.Continuation
    private let session: URLSession
    private let closeCodeBox = WatchPartyCloseCodeBox()
    private let ownsSession: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var relayBaseURL: String?
    private var roomCode: String?
    private var memberId: String?
    private var memberToken: String?
    private var isProtocolV2: Bool = false
    private var connectionState: WatchPartyConnectionState = .disconnected

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var isManualDisconnect: Bool = false
    /// Set once a terminal close code or a room:ended message is observed for the
    /// current connection; blocks any further reconnect attempt or state churn
    /// until a fresh user-initiated connect() resets it.
    private var isTerminallyClosed: Bool = false

    private var lastInboundAtMonotonicMs: Int64 = 0
    private var lastPingSentAtMs: Int64 = 0
    private var sendChainTail: Task<Result<Void, Error>, Never>?

    private static let heartbeatIntervalNanoseconds: UInt64 = 5_000_000_000
    private static let watchdogIntervalNanoseconds: UInt64 = 5_000_000_000
    private static let deadSocketTimeoutMs: Int64 = 16_000
    private static let maxReconnectAttempts: Int = 8
    private static let minReconnectBackoffSeconds: Double = 1.0
    private static let maxReconnectBackoffSeconds: Double = 15.0

    public init(session: URLSession? = nil) {
        let (stream, continuation) = AsyncStream.makeStream(of: WatchPartyTransportEvent.self)
        self.events = stream
        self.eventContinuation = continuation
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            let delegate = WatchPartySocketDelegate(box: closeCodeBox)
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            self.ownsSession = true
        }
    }

    deinit {
        receiveTask?.cancel()
        heartbeatTask?.cancel()
        watchdogTask?.cancel()
        reconnectTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        if ownsSession {
            session.invalidateAndCancel()
        }
        eventContinuation.finish()
    }

    // MARK: - Static Health Check

    public static func checkHealth(relayURL: String) async throws -> (ok: Bool, runtime: String, latencyMs: Int) {
        let base = try normalizeBaseURL(relayURL)
        guard let url = URL(string: "\(base)/v1/health") else {
            throw WatchPartyTransportError.invalidURL("\(base)/v1/health")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let start = CFAbsoluteTimeGetCurrent()
        let (data, response) = try await session.data(for: request)
        let latencyMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded()))

        try validateHTTPResponse(response, data: data)
        let decoded = try JSONDecoder().decode(HealthResponse.self, from: data)
        return (ok: decoded.ok, runtime: decoded.runtime ?? "unknown", latencyMs: latencyMs)
    }

    // MARK: - Room Lifecycle (REST + WS Upgrade)

    public func createRoom(
        relayURL: String,
        displayName: String,
        controlMode: WatchPartyControlMode,
        pauseOnMemberBuffering: Bool,
        media: WatchPartyMediaDescriptor?
    ) async throws -> WatchPartyRoomSnapshot {
        let base = try Self.normalizeBaseURL(relayURL)
        guard let url = URL(string: "\(base)/v1/rooms") else {
            throw WatchPartyTransportError.invalidURL("\(base)/v1/rooms")
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(
            CreateRoomPayload(
                displayName: displayName,
                controlMode: controlMode,
                pauseOnMemberBuffering: pauseOnMemberBuffering,
                media: media?.peerSafeCopy()
            )
        )

        let (data, response) = try await session.data(for: request)
        try Self.validateHTTPResponse(response, data: data)
        let decoded = try decoder.decode(CreateRoomResponse.self, from: data)

        teardownSocketOnly()
        self.relayBaseURL = base
        self.roomCode = decoded.roomCode
        self.memberId = decoded.memberId
        self.memberToken = decoded.memberToken
        self.isProtocolV2 = Self.isV2Protocol(decoded.protocolVersion)
        self.isManualDisconnect = false
        self.isTerminallyClosed = false
        self.reconnectAttempt = 0

        openWebSocket()
        return decoded.snapshot
    }

    public func joinRoom(
        relayURL: String,
        inviteCode: String,
        displayName: String
    ) async throws -> WatchPartyRoomSnapshot {
        let base = try Self.normalizeBaseURL(relayURL)
        guard let parsed = WatchPartyInviteParser.parse(inviteCode) else {
            throw WatchPartyTransportError.invalidInviteCode
        }
        let encodedRoomCode = parsed.roomCode.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parsed.roomCode
        guard let url = URL(string: "\(base)/v1/rooms/\(encodedRoomCode)/join") else {
            throw WatchPartyTransportError.invalidURL("\(base)/v1/rooms/\(encodedRoomCode)/join")
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(
            JoinRoomPayload(
                joinToken: parsed.joinToken,
                displayName: displayName
            )
        )

        let (data, response) = try await session.data(for: request)
        try Self.validateHTTPResponse(response, data: data)
        let decoded = try decoder.decode(JoinRoomResponse.self, from: data)

        teardownSocketOnly()
        self.relayBaseURL = base
        self.roomCode = parsed.roomCode
        self.memberId = decoded.memberId
        self.memberToken = decoded.memberToken
        self.isProtocolV2 = Self.isV2Protocol(decoded.protocolVersion)
        self.isManualDisconnect = false
        self.isTerminallyClosed = false
        self.reconnectAttempt = 0

        openWebSocket()
        return decoded.snapshot
    }

    private static func isV2Protocol(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        if let intVal = Int(raw) { return intVal >= 2 }
        return false
    }

    // MARK: - WatchPartyTransport Outbound Messages

    public func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?
    ) async throws {
        try await sendPlaybackUpdate(
            action: action,
            positionSeconds: positionSeconds,
            playbackRate: playbackRate,
            media: media,
            isBuffering: isBuffering,
            baseEpoch: nil
        )
    }

    public func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws {
        if action == "setMedia" || action == "media" {
            guard let media else { return }
            try await sendJSON(
                RoomControlMessage(
                    action: "setMedia",
                    controlMode: nil,
                    isLocked: nil,
                    memberId: nil,
                    pauseOnMemberBuffering: nil,
                    media: media.peerSafeCopy(),
                    baseEpoch: baseEpoch
                )
            )
            return
        }
        try await sendJSON(
            PlaybackUpdateMessage(
                action: action,
                positionSeconds: positionSeconds,
                playbackRate: playbackRate,
                isBuffering: isBuffering,
                baseEpoch: baseEpoch
            )
        )
    }

    public func sendChat(_ text: String) async throws {
        try await sendJSON(ChatSendMessage(text: text))
    }

    public func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?
    ) async throws {
        try await sendRoomControl(
            action: action,
            controlMode: controlMode,
            locked: locked,
            targetMemberId: targetMemberId,
            pauseOnMemberBuffering: pauseOnMemberBuffering,
            baseEpoch: nil
        )
    }

    public func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws {
        try await sendJSON(
            RoomControlMessage(
                action: action,
                controlMode: controlMode,
                isLocked: locked,
                memberId: targetMemberId,
                pauseOnMemberBuffering: pauseOnMemberBuffering,
                media: nil,
                baseEpoch: baseEpoch
            )
        )
    }

    public func resumeAnyway() async throws {
        try await sendJSON(SimpleTypeMessage(type: "room:resume_anyway"))
    }

    public func reportLocalMediaKey(_ mediaKey: String?) async throws {
        try await sendJSON(MediaKeyMessage(mediaKey: mediaKey))
    }

    public func leaveRoom() async {
        try? await sendJSON(SimpleTypeMessage(type: "room:leave"))
        await disconnect()
    }

    public func endRoom() async {
        try? await sendJSON(SimpleTypeMessage(type: "room:end"))
        await disconnect()
    }

    public func disconnect() async {
        isManualDisconnect = true
        teardownSocketOnly()
        relayBaseURL = nil
        roomCode = nil
        memberId = nil
        memberToken = nil
        isProtocolV2 = false
        reconnectAttempt = 0
        setConnectionState(.disconnected)
        // Keep `session` alive across disconnect() so the same client instance can
        // create/join subsequent rooms; `WatchPartySocketDelegate` only holds
        // `closeCodeBox` (no cycle back to `self`), and `deinit` invalidates `session`.
    }

    // MARK: - WebSocket Internals

    private func openWebSocket() {
        guard let relayBaseURL, let roomCode, let memberToken else {
            setConnectionState(.disconnected)
            return
        }
        guard let wsURL = buildWebSocketURL(
            baseURL: relayBaseURL,
            roomCode: roomCode,
            memberToken: memberToken,
            includeTokenQuery: !isProtocolV2
        ) else {
            eventContinuation.yield(.error("Invalid Watch Party WebSocket URL"))
            setConnectionState(.disconnected)
            return
        }

        teardownSocketOnly()
        closeCodeBox.reset()
        setConnectionState(reconnectAttempt > 0 ? .reconnecting : .connecting)
        lastInboundAtMonotonicMs = nowMonotonicMs()

        let task = session.webSocketTask(with: wsURL)
        self.webSocketTask = task
        task.resume()

        startReceiveLoop(for: task)
        startHeartbeatLoop(for: task)
        startWatchdogLoop(for: task)

        let usesV2Auth = isProtocolV2
        Task { [weak self] in
            guard let self else { return }
            do {
                if usesV2Auth {
                    let authText = await self.buildAuthFramePayload(token: memberToken)
                    try await task.send(.string(authText))
                }
                let pingText = await self.buildPingPayload()
                try await task.send(.string(pingText))
                await self.markConnectedIfCurrent(task)
            } catch {
                // Receive loop handles reconnect on socket failure.
            }
        }
    }

    private func buildAuthFramePayload(token: String) -> String {
        let frame = AuthFrame(token: token)
        guard let data = try? encoder.encode(frame), let text = String(data: data, encoding: .utf8) else {
            return "{\"type\":\"auth\",\"token\":\"\(token)\"}"
        }
        return text
    }

    private func buildPingPayload() -> String {
        lastPingSentAtMs = nowWallMs()
        let msg = PingMessage(clientTimeMs: lastPingSentAtMs)
        guard let data = try? encoder.encode(msg), let text = String(data: data, encoding: .utf8) else {
            return "ping"
        }
        return text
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
                guard !Task.isCancelled, let self else { return }
                do {
                    let payload = await self.buildPingPayload()
                    try await task.send(.string(payload))
                } catch {
                    await self.handleSocketFailure(error, from: task)
                    return
                }
            }
        }
    }

    private func startWatchdogLoop(for task: URLSessionWebSocketTask) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.watchdogIntervalNanoseconds)
                guard !Task.isCancelled, let self else { return }
                await self.checkWatchdog(for: task)
            }
        }
    }

    private func checkWatchdog(for task: URLSessionWebSocketTask) async {
        guard webSocketTask === task else { return }
        let elapsed = nowMonotonicMs() - lastInboundAtMonotonicMs
        guard elapsed > Self.deadSocketTimeoutMs else { return }
        DonbyLogger.shared.log(
            "WatchParty relay WebSocket watchdog: no inbound for \(elapsed)ms, forcing reconnect",
            level: .warning,
            subsystem: "WatchParty"
        )
        task.cancel(with: .abnormalClosure, reason: nil)
        await handleSocketFailure(WatchPartyTransportError.notConnected, from: task)
    }

    private func markConnectedIfCurrent(_ task: URLSessionWebSocketTask) {
        guard webSocketTask === task else { return }
        reconnectAttempt = 0
        lastInboundAtMonotonicMs = nowMonotonicMs()
        setConnectionState(.connected)
    }

    /// Prefers the close code captured by `URLSessionWebSocketDelegate.didCloseWith`
    /// (authoritative, but delivered asynchronously). Falls back to the task's own
    /// `closeCode` property, retrying briefly since it can still read `.invalid`(0)
    /// for a moment after `receive()` throws even for a genuine terminal close.
    private func resolveTerminalCloseCode(for task: URLSessionWebSocketTask) async -> (code: Int, reason: String)? {
        if let boxed = closeCodeBox.current() {
            return (boxed.code.rawValue, boxed.reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        }
        if task.closeCode.rawValue != 0 {
            return (task.closeCode.rawValue, task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        if let boxed = closeCodeBox.current() {
            return (boxed.code.rawValue, boxed.reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        }
        guard task.closeCode.rawValue != 0 else { return nil }
        return (task.closeCode.rawValue, task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
    }

    private func handleSocketFailure(_ error: Error, from task: URLSessionWebSocketTask) async {
        guard webSocketTask === task else { return }

        // A room:ended message (kick/replace/etc.) already tore this connection
        // down and is terminal; the subsequent WS close/error callback must not
        // re-enter reconnect logic or re-emit state churn.
        if isTerminallyClosed {
            return
        }

        if let resolved = await resolveTerminalCloseCode(for: task),
           let terminalCode = WatchPartyCloseCode(closeCode: resolved.code) {
            let reasonText = resolved.reason
            isTerminallyClosed = true
            teardownSocketOnly()
            isManualDisconnect = true
            setConnectionState(.disconnected)
            eventContinuation.yield(.closed(code: terminalCode, reason: reasonText))
            switch terminalCode {
            case .roomEnded, .kicked, .roomNotFound:
                eventContinuation.yield(
                    .roomEnded(reason: reasonText.isEmpty ? Self.defaultReason(for: terminalCode) : reasonText)
                )
            default:
                break
            }
            return
        }

        teardownSocketOnly()

        if isManualDisconnect || memberToken == nil || roomCode == nil || relayBaseURL == nil {
            setConnectionState(.disconnected)
            return
        }

        guard reconnectAttempt < Self.maxReconnectAttempts else {
            isManualDisconnect = true
            setConnectionState(.disconnected)
            eventContinuation.yield(.error("Watch Party connection lost after \(Self.maxReconnectAttempts) reconnect attempts"))
            return
        }

        let base = min(
            Self.maxReconnectBackoffSeconds,
            Self.minReconnectBackoffSeconds * pow(2.0, Double(reconnectAttempt))
        )
        let jitter = Double.random(in: 0...(base * 0.3))
        let delaySeconds = min(Self.maxReconnectBackoffSeconds, base + jitter)
        reconnectAttempt += 1
        setConnectionState(.reconnecting)

        let delayText = String(format: "%.1f", delaySeconds)
        DonbyLogger.shared.log(
            "WatchParty relay WebSocket disconnected (\(error.localizedDescription)); reconnecting in \(delayText)s (attempt \(reconnectAttempt)/\(Self.maxReconnectAttempts))",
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

    private static func closeCode(forRoomEndedReason reason: String?) -> WatchPartyCloseCode {
        switch reason {
        case "kicked": return .kicked
        case "replaced": return .replaced
        case "room_not_found": return .roomNotFound
        case "room_locked", "room_full": return .roomLockedOrFull
        default: return .roomEnded
        }
    }

    private static func defaultReason(for code: WatchPartyCloseCode) -> String {
        switch code {
        case .replaced: return "Replaced by a new connection"
        case .roomEnded: return "Room ended"
        case .kicked: return "Removed from the room"
        case .roomNotFound: return "Room not found"
        case .unauthorized: return "Unauthorized"
        case .roomLockedOrFull: return "Room is locked or full"
        }
    }

    private func attemptReconnectIfNeeded() {
        guard !isTerminallyClosed, !isManualDisconnect, relayBaseURL != nil, roomCode != nil, memberToken != nil else {
            return
        }
        openWebSocket()
    }

    private func teardownSocketOnly() {
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        sendChainTail = nil
    }

    private func setConnectionState(_ next: WatchPartyConnectionState) {
        guard connectionState != next else { return }
        connectionState = next
        eventContinuation.yield(.connectionStateChanged(next))
    }

    private func nowMonotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    private func nowWallMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    /// All outbound sends funnel through here so state:update / chat:send / room:control /
    /// room:resume_anyway / member:media frames are strictly ordered on the wire, even if two
    /// callers race to send concurrently.
    private func sendJSON<T: Encodable>(_ payload: T) async throws {
        guard webSocketTask != nil else {
            throw WatchPartyTransportError.notConnected
        }
        let data = try encoder.encode(payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw WatchPartyTransportError.decodingError("Failed to encode UTF-8 payload")
        }
        try await sendSerialized(text)
    }

    private func sendSerialized(_ text: String) async throws {
        let previousTail = sendChainTail
        let currentTask = Task<Result<Void, Error>, Never> { [weak self] in
            _ = await previousTail?.value
            guard let self else { return .success(()) }
            do {
                try await self.rawSend(text)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        sendChainTail = currentTask
        switch await currentTask.value {
        case .success:
            return
        case .failure(let error):
            throw error
        }
    }

    private func rawSend(_ text: String) async throws {
        guard let webSocketTask else {
            throw WatchPartyTransportError.notConnected
        }
        try await webSocketTask.send(.string(text))
    }

    // MARK: - Wire Decoding

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message) {
        lastInboundAtMonotonicMs = nowMonotonicMs()

        let data: Data
        switch message {
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "pong" || trimmed.isEmpty {
                return
            }
            guard let raw = trimmed.data(using: .utf8) else { return }
            data = raw
        case .data(let raw):
            data = raw
        @unknown default:
            return
        }

        guard let envelope = try? decoder.decode(InboundEnvelope.self, from: data) else {
            return
        }

        switch envelope.type {
        case "pong":
            if let payload = try? decoder.decode(PongEnvelope.self, from: data) {
                let clientSend = payload.clientTimeMs ?? lastPingSentAtMs
                eventContinuation.yield(
                    .clockSync(
                        clientSendMs: clientSend,
                        serverNowMs: payload.serverTimeMs ?? clientSend,
                        clientReceiveMs: nowWallMs()
                    )
                )
            }

        case "state:snapshot":
            do {
                let payload = try decoder.decode(StateSnapshotEnvelope.self, from: data)
                eventContinuation.yield(
                    .snapshot(
                        payload.snapshot,
                        relayElapsedMs: payload.relayElapsedMs ?? 0,
                        explicitSeek: payload.explicitSeek ?? false
                    )
                )
            } catch {
                eventContinuation.yield(.error("Failed to decode room snapshot: \(error.localizedDescription)"))
            }

        case "chat:message":
            if let payload = try? decoder.decode(ChatMessageEnvelope.self, from: data) {
                eventContinuation.yield(.chatMessage(payload.message))
            }

        case "room:ended":
            let payload = try? decoder.decode(RoomEndedEnvelope.self, from: data)
            let reasonText = payload?.reason ?? "Room ended"
            isTerminallyClosed = true
            isManualDisconnect = true
            teardownSocketOnly()
            setConnectionState(.disconnected)
            eventContinuation.yield(.closed(code: Self.closeCode(forRoomEndedReason: payload?.reason), reason: reasonText))
            eventContinuation.yield(.roomEnded(reason: reasonText))

        case "error":
            if let payload = try? decoder.decode(ErrorEnvelope.self, from: data) {
                if payload.code == "stale_epoch" {
                    eventContinuation.yield(.staleEpoch(currentEpoch: payload.currentEpoch ?? 0))
                } else {
                    let text = payload.message ?? payload.code ?? "Relay error"
                    eventContinuation.yield(.error(text))
                }
            }

        default:
            break
        }
    }

    // MARK: - URL & HTTP Helpers

    private static func normalizeBaseURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WatchPartyTransportError.invalidURL(raw)
        }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw WatchPartyTransportError.invalidURL(raw)
        }
        components.query = nil
        components.fragment = nil
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path
        guard let normalized = components.string else {
            throw WatchPartyTransportError.invalidURL(raw)
        }
        return normalized
    }

    private func buildWebSocketURL(
        baseURL: String,
        roomCode: String,
        memberToken: String,
        includeTokenQuery: Bool
    ) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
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
        let encodedCode = roomCode.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? roomCode
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/v1/rooms/\(encodedCode)/ws"
        if includeTokenQuery {
            components.queryItems = [URLQueryItem(name: "token", value: memberToken)]
        } else {
            components.queryItems = nil
        }
        return components.url
    }

    private static func validateHTTPResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let parsed = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: data)
            let message = parsed?.error?.message
                ?? parsed?.message
                ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
            throw WatchPartyTransportError.httpError(statusCode: http.statusCode, message: message)
        }
    }
}
