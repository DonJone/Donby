import Foundation
import DonbyCore

public enum WatchPartyConnectionState: String, Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting
}

public struct JellyfinSyncPlayGroupSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var participants: [String]
    public var state: String

    public init(
        id: String,
        name: String,
        participants: [String] = [],
        state: String = "Idle"
    ) {
        self.id = id
        self.name = name
        self.participants = participants
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case participants
        case state
        case groupId = "GroupId"
        case groupName = "GroupName"
        case participantsPascal = "Participants"
        case statePascal = "State"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = (try? c.decodeIfPresent(String.self, forKey: .id))
            ?? (try? c.decodeIfPresent(String.self, forKey: .groupId))
        guard let decodedId, !decodedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                .init(codingPath: c.codingPath, debugDescription: "Missing JellyfinSyncPlayGroupSummary id/GroupId")
            )
        }
        self.id = decodedId
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name))
            ?? (try? c.decodeIfPresent(String.self, forKey: .groupName))
            ?? ""
        self.participants = (try? c.decodeIfPresent([String].self, forKey: .participants))
            ?? (try? c.decodeIfPresent([String].self, forKey: .participantsPascal))
            ?? []
        self.state = (try? c.decodeIfPresent(String.self, forKey: .state))
            ?? (try? c.decodeIfPresent(String.self, forKey: .statePascal))
            ?? "Idle"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(participants, forKey: .participants)
        try c.encode(state, forKey: .state)
    }
}

public enum WatchPartyTransportEvent: Sendable {
    case snapshot(WatchPartyRoomSnapshot, relayElapsedMs: Int64, explicitSeek: Bool)
    case chatMessage(WatchPartyChatMessage)
    case roomEnded(reason: String)
    case connectionStateChanged(WatchPartyConnectionState)
    case error(String)

    /// Protocol v2: emitted on every ping/pong round-trip so callers can maintain an
    /// NTP-style clock offset estimate (client send time, server's reported now, client receive time).
    case clockSync(clientSendMs: Int64, serverNowMs: Int64, clientReceiveMs: Int64)

    /// Protocol v2: a mutation was rejected because its `baseEpoch` no longer matches the
    /// room's current epoch (compare-and-swap miss). Callers should refresh from the latest
    /// snapshot (already pushed alongside this error by the relay) before retrying.
    case staleEpoch(currentEpoch: Int64)

    /// Protocol v2: the WebSocket closed with a well-known taxonomy code. This is always a
    /// terminal event for the current connection -- the transport will not attempt to reconnect
    /// when one of these is observed.
    case closed(code: WatchPartyCloseCode, reason: String)
}

public enum WatchPartyTransportError: LocalizedError, Sendable {
    case invalidURL(String)
    case invalidInviteCode
    case notConnected
    case httpError(statusCode: Int, message: String)
    case decodingError(String)
    case unsupportedOperation(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid Watch Party URL: \(url)"
        case .invalidInviteCode:
            return "Invalid Watch Party invite code"
        case .notConnected:
            return "Watch Party transport is not connected"
        case .httpError(let statusCode, let message):
            if message.isEmpty {
                return "Watch Party request failed with HTTP \(statusCode)"
            }
            return "Watch Party request failed (HTTP \(statusCode)): \(message)"
        case .decodingError(let detail):
            return "Watch Party payload decoding failed: \(detail)"
        case .unsupportedOperation(let detail):
            return detail
        }
    }
}

public protocol WatchPartyTransport: Sendable {
    var events: AsyncStream<WatchPartyTransportEvent> { get }

    func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?
    ) async throws

    func sendChat(_ text: String) async throws

    func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?
    ) async throws

    func leaveRoom() async
    func endRoom() async
    func disconnect() async

    // MARK: - Protocol v2 additions (default no-op implementations below keep every existing
    // conformer, e.g. JellyfinSyncPlayClient, compiling without any changes).

    /// Host-only: clears a server-side "paused by buffering" override so playback resumes even
    /// though a guest is still buffering.
    func resumeAnyway() async throws

    /// Reports the local member's canonical media key (see `WatchPartyMediaDescriptor.canonicalMediaKey`)
    /// so the relay/other members can detect "different media" without re-broadcasting the full descriptor.
    func reportLocalMediaKey(_ mediaKey: String?) async throws

    /// `baseEpoch`-aware overload for compare-and-swap semantics: when non-nil, the relay should
    /// reject the mutation (emitting `.staleEpoch`) if the room's current epoch has moved past it.
    func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws

    /// `baseEpoch`-aware overload, see `sendPlaybackUpdate(... baseEpoch:)`.
    func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws
}

public extension WatchPartyTransport {
    func resumeAnyway() async throws {
        throw WatchPartyTransportError.unsupportedOperation("This Watch Party transport does not support resumeAnyway")
    }

    func reportLocalMediaKey(_ mediaKey: String?) async throws {
        // No-op by default: transports that don't model a mediaKey (e.g. Jellyfin SyncPlay) simply ignore this.
    }

    func sendPlaybackUpdate(
        action: String,
        positionSeconds: Double?,
        playbackRate: Double?,
        media: WatchPartyMediaDescriptor?,
        isBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws {
        // Default: ignore baseEpoch and fall back to the v1 signature.
        try await sendPlaybackUpdate(
            action: action,
            positionSeconds: positionSeconds,
            playbackRate: playbackRate,
            media: media,
            isBuffering: isBuffering
        )
    }

    func sendRoomControl(
        action: String,
        controlMode: WatchPartyControlMode?,
        locked: Bool?,
        targetMemberId: String?,
        pauseOnMemberBuffering: Bool?,
        baseEpoch: Int64?
    ) async throws {
        // Default: ignore baseEpoch and fall back to the v1 signature.
        try await sendRoomControl(
            action: action,
            controlMode: controlMode,
            locked: locked,
            targetMemberId: targetMemberId,
            pauseOnMemberBuffering: pauseOnMemberBuffering
        )
    }
}
