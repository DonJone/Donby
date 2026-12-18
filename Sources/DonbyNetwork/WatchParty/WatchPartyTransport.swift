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
}
