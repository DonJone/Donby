import Foundation
import DonbyCore

/// Thread-safe box that receives the terminal WebSocket close code via
/// `URLSessionWebSocketDelegate`, independent of the actor's own task-isolated
/// state. `URLSessionWebSocketTask.closeCode` is populated asynchronously by
/// the underlying session machinery, so reading it synchronously right after
/// `receive()` throws can race and observe `.invalid` even for a real
/// terminal close; this delegate callback is the authoritative signal.
final class WatchPartyCloseCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var observed: (code: URLSessionWebSocketTask.CloseCode, reason: Data?)?

    func record(_ code: URLSessionWebSocketTask.CloseCode, _ reason: Data?) {
        lock.lock(); defer { lock.unlock() }
        observed = (code, reason)
    }

    func current() -> (code: URLSessionWebSocketTask.CloseCode, reason: Data?)? {
        lock.lock(); defer { lock.unlock() }
        return observed
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        observed = nil
    }
}

final class WatchPartySocketDelegate: NSObject, URLSessionWebSocketDelegate {
    private let box: WatchPartyCloseCodeBox

    init(box: WatchPartyCloseCodeBox) {
        self.box = box
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        box.record(closeCode, reason)
    }
}

// Wire DTOs (REST payloads/responses + WebSocket message envelopes) for
// `WatchPartyRelayClient`, split out of the main file to keep both under the
// <=800 line Swift source gate. Pure data types, zero behavior here; all
// encoding/decoding call sites remain in WatchPartyRelayClient.swift.
extension WatchPartyRelayClient {

    // MARK: - Static Health Check

    struct HealthResponse: Decodable {
        let ok: Bool
        let runtime: String?
    }

    // MARK: - Room Lifecycle (REST + WS Upgrade)

    struct CreateRoomPayload: Encodable {
        let displayName: String
        let controlMode: WatchPartyControlMode
        let pauseOnMemberBuffering: Bool
        let media: WatchPartyMediaDescriptor?
    }

    struct CreateRoomResponse: Decodable {
        let roomCode: String
        let joinToken: String
        let inviteCode: String
        let memberId: String
        let memberToken: String
        let snapshot: WatchPartyRoomSnapshot
        let protocolVersion: String?
    }

    struct JoinRoomPayload: Encodable {
        let joinToken: String
        let displayName: String
    }

    struct JoinRoomResponse: Decodable {
        let memberId: String
        let memberToken: String
        let snapshot: WatchPartyRoomSnapshot
        let protocolVersion: String?
    }

    // MARK: - WatchPartyTransport Outbound Messages

    struct PlaybackUpdateMessage: Encodable {
        let type = "state:update"
        let action: String
        let positionSeconds: Double?
        let playbackRate: Double?
        let isBuffering: Bool?
        let baseEpoch: Int64?
    }

    struct ChatSendMessage: Encodable {
        let type = "chat:send"
        let text: String
    }

    struct RoomControlMessage: Encodable {
        let type = "room:control"
        let action: String
        let controlMode: WatchPartyControlMode?
        let isLocked: Bool?
        let memberId: String?
        let pauseOnMemberBuffering: Bool?
        let media: WatchPartyMediaDescriptor?
        let baseEpoch: Int64?
    }

    struct SimpleTypeMessage: Encodable {
        let type: String
    }

    struct MediaKeyMessage: Encodable {
        let type = "member:media"
        let mediaKey: String?
    }

    struct AuthFrame: Encodable {
        let type = "auth"
        let token: String
    }

    struct PingMessage: Encodable {
        let type = "ping"
        let clientTimeMs: Int64
    }

    // MARK: - Wire Decoding

    struct InboundEnvelope: Decodable {
        let type: String
    }

    struct StateSnapshotEnvelope: Decodable {
        let snapshot: WatchPartyRoomSnapshot
        let relayElapsedMs: Int64?
        let explicitSeek: Bool?
    }

    struct ChatMessageEnvelope: Decodable {
        let message: WatchPartyChatMessage
    }

    struct RoomEndedEnvelope: Decodable {
        let reason: String?
    }

    struct ErrorEnvelope: Decodable {
        let code: String?
        let message: String?
        let currentEpoch: Int64?
    }

    struct PongEnvelope: Decodable {
        let clientTimeMs: Int64?
        let serverTimeMs: Int64?
    }

    // MARK: - HTTP Error Decoding

    struct ApiErrorEnvelope: Decodable {
        struct Inner: Decodable {
            let code: String?
            let message: String?
        }
        let error: Inner?
        let message: String?
    }
}
