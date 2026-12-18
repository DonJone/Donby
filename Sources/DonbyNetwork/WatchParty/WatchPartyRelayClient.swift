import Foundation
import DonbyCore

public actor WatchPartyRelayClient: WatchPartyTransport {
    public nonisolated let events: AsyncStream<WatchPartyTransportEvent>

    private let eventContinuation: AsyncStream<WatchPartyTransportEvent>.Continuation
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var relayBaseURL: String?
    private var roomCode: String?
    private var memberId: String?
    private var memberToken: String?
    private var connectionState: WatchPartyConnectionState = .disconnected

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var isManualDisconnect: Bool = false

    private static let heartbeatIntervalNanoseconds: UInt64 = 15_000_000_000
    private static let maxReconnectBackoffSeconds: Double = 30.0

    public init(session: URLSession? = nil) {
        let (stream, continuation) = AsyncStream.makeStream(of: WatchPartyTransportEvent.self)
        self.events = stream
        self.eventContinuation = continuation
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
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

    // MARK: - Static Health Check

    private struct HealthResponse: Decodable {
        let ok: Bool
        let runtime: String?
    }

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

    private struct CreateRoomPayload: Encodable {
        let displayName: String
        let controlMode: WatchPartyControlMode
        let pauseOnMemberBuffering: Bool
        let media: WatchPartyMediaDescriptor?
    }

    private struct CreateRoomResponse: Decodable {
        let roomCode: String
        let joinToken: String
        let inviteCode: String
        let memberId: String
        let memberToken: String
        let snapshot: WatchPartyRoomSnapshot
    }

    private struct JoinRoomPayload: Encodable {
        let joinToken: String
        let displayName: String
    }

    private struct JoinRoomResponse: Decodable {
        let memberId: String
        let memberToken: String
        let snapshot: WatchPartyRoomSnapshot
    }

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
                media: media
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
        self.isManualDisconnect = false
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
        self.isManualDisconnect = false
        self.reconnectAttempt = 0

        openWebSocket()
        return decoded.snapshot
    }

    // MARK: - WatchPartyTransport Outbound Messages

    private struct PlaybackUpdateMessage: Encodable {
        let type = "state:update"
        let action: String
        let positionSeconds: Double?
        let playbackRate: Double?
        let isBuffering: Bool?
    }

    private struct ChatSendMessage: Encodable {
        let type = "chat:send"
        let text: String
    }

    private struct RoomControlMessage: Encodable {
        let type = "room:control"
        let action: String
        let controlMode: WatchPartyControlMode?
        let isLocked: Bool?
        let memberId: String?
        let pauseOnMemberBuffering: Bool?
        let media: WatchPartyMediaDescriptor?
    }

    private struct SimpleTypeMessage: Encodable {
        let type: String
    }

    public func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?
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
                    media: media
                )
            )
            return
        }
        try await sendJSON(
            PlaybackUpdateMessage(
                action: action,
                positionSeconds: positionSeconds,
                playbackRate: playbackRate,
                isBuffering: isBuffering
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
        try await sendJSON(
            RoomControlMessage(
                action: action,
                controlMode: controlMode,
                isLocked: locked,
                memberId: targetMemberId,
                pauseOnMemberBuffering: pauseOnMemberBuffering,
                media: nil
            )
        )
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
        reconnectAttempt = 0
        setConnectionState(.disconnected)
    }

    // MARK: - WebSocket Internals

    private func openWebSocket() {
        guard let relayBaseURL, let roomCode, let memberToken else {
            setConnectionState(.disconnected)
            return
        }
        guard let wsURL = buildWebSocketURL(baseURL: relayBaseURL, roomCode: roomCode, memberToken: memberToken) else {
            eventContinuation.yield(.error("Invalid Watch Party WebSocket URL"))
            setConnectionState(.disconnected)
            return
        }

        teardownSocketOnly()
        setConnectionState(reconnectAttempt > 0 ? .reconnecting : .connecting)

        let task = session.webSocketTask(with: wsURL)
        self.webSocketTask = task
        task.resume()

        startReceiveLoop(for: task)
        startHeartbeatLoop(for: task)

        Task { [weak self] in
            guard let self else { return }
            do {
                try await task.send(.string("ping"))
                await self.markConnectedIfCurrent(task)
            } catch {
                // Receive loop handles reconnect on socket failure.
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
                    try await task.send(.string("ping"))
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

        if isManualDisconnect || memberToken == nil || roomCode == nil || relayBaseURL == nil {
            setConnectionState(.disconnected)
            return
        }

        let delaySeconds = min(Self.maxReconnectBackoffSeconds, pow(2.0, Double(reconnectAttempt)))
        reconnectAttempt += 1
        setConnectionState(.reconnecting)

        DonbyLogger.shared.log(
            "WatchParty relay WebSocket disconnected (\(error.localizedDescription)); reconnecting in \(Int(delaySeconds))s",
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
        guard !isManualDisconnect, relayBaseURL != nil, roomCode != nil, memberToken != nil else {
            return
        }
        openWebSocket()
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

    private func sendJSON<T: Encodable>(_ payload: T) async throws {
        guard let webSocketTask else {
            throw WatchPartyTransportError.notConnected
        }
        let data = try encoder.encode(payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw WatchPartyTransportError.decodingError("Failed to encode UTF-8 payload")
        }
        try await webSocketTask.send(.string(text))
    }

    // MARK: - Wire Decoding

    private struct InboundEnvelope: Decodable {
        let type: String
    }

    private struct StateSnapshotEnvelope: Decodable {
        let snapshot: WatchPartyRoomSnapshot
        let relayElapsedMs: Int64?
        let explicitSeek: Bool?
    }

    private struct ChatMessageEnvelope: Decodable {
        let message: WatchPartyChatMessage
    }

    private struct RoomEndedEnvelope: Decodable {
        let reason: String?
    }

    private struct ErrorEnvelope: Decodable {
        let code: String?
        let message: String?
    }

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message) {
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
            isManualDisconnect = true
            teardownSocketOnly()
            setConnectionState(.disconnected)
            eventContinuation.yield(.roomEnded(reason: payload?.reason ?? "Room ended"))

        case "error":
            if let payload = try? decoder.decode(ErrorEnvelope.self, from: data) {
                let text = payload.message ?? payload.code ?? "Relay error"
                eventContinuation.yield(.error(text))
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

    private func buildWebSocketURL(baseURL: String, roomCode: String, memberToken: String) -> URL? {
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
        components.queryItems = [URLQueryItem(name: "token", value: memberToken)]
        return components.url
    }

    private struct ApiErrorEnvelope: Decodable {
        struct Inner: Decodable {
            let code: String?
            let message: String?
        }
        let error: Inner?
        let message: String?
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
