import Foundation
import CryptoKit

public enum WatchPartyRole: String, Codable, Sendable {
    case host
    case member
}

public enum WatchPartyControlMode: String, Codable, Sendable, CaseIterable {
    case shared
    case hostOnly
}

public enum WatchPartyBackendKind: String, Codable, Sendable, CaseIterable {
    case universalRelay
    case jellyfinSyncPlay
    case uhdNow
}

public enum WatchPartyPlaybackState: String, Codable, Sendable {
    case playing
    case paused
    case buffering
}

/// High-level client-visible phase of a Watch Party session (connection + playback lifecycle).
public enum WatchPartyPhase: String, Codable, Sendable, Equatable {
    case idle
    case connecting
    case waitingMedia
    case playing
    case buffering
    case reconnecting
    case ended
    case error
}

/// Relay WebSocket close code taxonomy (protocol v2), mirrored from the relay's core/constants.
public enum WatchPartyCloseCode: Int, Codable, Sendable, Equatable {
    case replaced = 4000
    case roomEnded = 4001
    case kicked = 4003
    case roomNotFound = 4004
    case unauthorized = 4008
    case roomLockedOrFull = 4009

    /// All defined close codes represent a terminal state for the current connection.
    public var isTerminal: Bool { true }

    public init?(closeCode: Int) {
        self.init(rawValue: closeCode)
    }
}

/// Helpers for keeping sensitive identifiers out of peer-broadcast payloads.
public enum WatchPartySecurity {
    /// Returns a 24-hex-char SHA-256 prefix of `raw`, or "" if the trimmed input is empty.
    public static func hashServerFingerprint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(24))
    }

    static func isHexHash24(_ value: String) -> Bool {
        guard value.count == 24 else { return false }
        return value.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }
}

public struct WatchPartyMediaDescriptor: Codable, Sendable, Equatable {
    public var serverFingerprint: String?
    public var itemId: String?
    public var providerIds: [String: String]
    public var seriesName: String?
    public var seasonNumber: Int?
    public var episodeNumber: Int?
    public var title: String
    public var runtimeTicks: Int64?
    public var localFilename: String?
    public var tvdbId: String?

    public init(
        serverFingerprint: String? = nil,
        itemId: String? = nil,
        providerIds: [String: String] = [:],
        seriesName: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        title: String,
        runtimeTicks: Int64? = nil,
        localFilename: String? = nil,
        tvdbId: String? = nil
    ) {
        self.serverFingerprint = serverFingerprint
        self.itemId = itemId
        self.providerIds = providerIds
        self.seriesName = seriesName
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.title = title
        self.runtimeTicks = runtimeTicks
        self.localFilename = localFilename
        self.tvdbId = tvdbId
    }

    public static func normalizeServerFingerprint(_ urlString: String) -> String? {
        guard let components = URLComponents(string: urlString),
              let scheme = components.scheme,
              let host = components.host else {
            return nil
        }
        let lowerScheme = scheme.lowercased()
        let lowerHost = host.lowercased()
        if let port = components.port {
            return "\(lowerScheme)://\(lowerHost):\(port)"
        }
        return "\(lowerScheme)://\(lowerHost)"
    }

    public static func normalizedProviderIds(_ raw: [String: String]?) -> [String: String] {
        guard let raw else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in raw {
            let normalizedKey = key.lowercased()
            let normalizedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalizedValue.isEmpty {
                result[normalizedKey] = normalizedValue
            }
        }
        return result
    }

    /// A copy with peer-unsafe fields removed/hashed before broadcasting to other room members.
    public func peerSafeCopy() -> WatchPartyMediaDescriptor {
        var copy = self
        copy.localFilename = nil
        if let fingerprint = copy.serverFingerprint, !fingerprint.isEmpty {
            let alreadyHashed = fingerprint.hasPrefix("sha256:") || WatchPartySecurity.isHexHash24(fingerprint)
            if !alreadyHashed {
                copy.serverFingerprint = "sha256:" + WatchPartySecurity.hashServerFingerprint(fingerprint)
            }
        }
        return copy
    }

    /// Deterministic key used to detect "different media" across members: prefers provider IDs,
    /// falls back to normalized title + season/episode.
    public var canonicalMediaKey: String {
        let sortedProviders = providerIds.sorted { $0.key < $1.key }
        if !sortedProviders.isEmpty {
            let joined = sortedProviders.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
            return "p:" + joined
        }
        var key = "t:" + title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let season = seasonNumber {
            key += ":s\(season)"
        }
        if let episode = episodeNumber {
            key += ":e\(episode)"
        }
        return key
    }
}

public struct WatchPartyMember: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var role: WatchPartyRole
    public var isBuffering: Bool
    public var positionSeconds: Double
    public var driftMs: Int
    public var isConnected: Bool
    public var mediaKey: String?

    public init(
        id: String,
        displayName: String,
        role: WatchPartyRole,
        isBuffering: Bool = false,
        positionSeconds: Double = 0,
        driftMs: Int = 0,
        isConnected: Bool = true,
        mediaKey: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.isBuffering = isBuffering
        self.positionSeconds = positionSeconds
        self.driftMs = driftMs
        self.isConnected = isConnected
        self.mediaKey = mediaKey
    }
}

public struct WatchPartyChatMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var senderId: String
    public var senderName: String
    public var text: String
    public var timestampMs: Int64

    public init(
        id: String,
        senderId: String,
        senderName: String,
        text: String,
        timestampMs: Int64
    ) {
        self.id = id
        self.senderId = senderId
        self.senderName = senderName
        self.text = text
        self.timestampMs = timestampMs
    }
}

public struct WatchPartyRoomSnapshot: Codable, Sendable, Equatable {
    public var roomCode: String
    public var inviteCode: String
    public var backend: WatchPartyBackendKind
    public var controlMode: WatchPartyControlMode
    public var isLocked: Bool
    public var hostMemberId: String
    public var localMemberId: String
    public var epoch: Int
    public var media: WatchPartyMediaDescriptor?
    public var playbackState: WatchPartyPlaybackState
    public var positionSeconds: Double
    public var playbackRate: Double
    public var playbackAgeMs: Int64
    public var pauseOnMemberBuffering: Bool
    public var members: [WatchPartyMember]
    public var recentChat: [WatchPartyChatMessage]

    public init(
        roomCode: String,
        inviteCode: String,
        backend: WatchPartyBackendKind,
        controlMode: WatchPartyControlMode,
        isLocked: Bool = false,
        hostMemberId: String,
        localMemberId: String,
        epoch: Int = 0,
        media: WatchPartyMediaDescriptor? = nil,
        playbackState: WatchPartyPlaybackState = .paused,
        positionSeconds: Double = 0,
        playbackRate: Double = 1.0,
        playbackAgeMs: Int64 = 0,
        pauseOnMemberBuffering: Bool = true,
        members: [WatchPartyMember] = [],
        recentChat: [WatchPartyChatMessage] = []
    ) {
        self.roomCode = roomCode
        self.inviteCode = inviteCode
        self.backend = backend
        self.controlMode = controlMode
        self.isLocked = isLocked
        self.hostMemberId = hostMemberId
        self.localMemberId = localMemberId
        self.epoch = epoch
        self.media = media
        self.playbackState = playbackState
        self.positionSeconds = positionSeconds
        self.playbackRate = playbackRate
        self.playbackAgeMs = playbackAgeMs
        self.pauseOnMemberBuffering = pauseOnMemberBuffering
        self.members = members
        self.recentChat = recentChat
    }

    public var isHost: Bool {
        localMemberId == hostMemberId
    }

    public var canControlPlayback: Bool {
        switch controlMode {
        case .shared:
            return true
        case .hostOnly:
            return isHost
        }
    }

    public func extrapolatedPositionSeconds(additionalElapsedSeconds: Double = 0) -> Double {
        guard playbackState == .playing else {
            return positionSeconds
        }
        let ageSeconds = Double(playbackAgeMs) / 1000.0
        return positionSeconds + (ageSeconds + additionalElapsedSeconds) * playbackRate
    }
}

public enum WatchPartyInviteParser {
    /// Parses free-form invite text (a pasted deep link, a CODE:TOKEN/CODE TOKEN/CODE-TOKEN
    /// pair, or multi-line share text containing any of those) into a room code + join token.
    ///
    /// Priority order:
    /// 1. An embedded donby://watchparty/... or other invite URL (scanned line-by-line so a
    ///    free-text title line above it never blocks the real link).
    /// 2. An explicit CODE:TOKEN / CODE TOKEN / CODE-TOKEN pair, scanned line-by-line. Colon
    ///    and space splits only ever split ONCE (on the first delimiter) and a lone-token line
    ///    only ever splits on the FIRST hyphen, so a base64url join token that itself contains
    ///    '-'/'_' is never truncated or mis-split.
    public static func parse(_ raw: String) -> (roomCode: String, joinToken: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        for line in lines {
            if let result = parseInviteURL(line) {
                return result
            }
        }

        for line in lines {
            if let result = parseLineAsPair(line) {
                return result
            }
        }

        return nil
    }

    private static func isValidRoomCode(_ value: String) -> Bool {
        (4...12).contains(value.count) && value.allSatisfy { ($0.isASCII && $0.isLetter) || $0.isNumber }
    }

    private static func isValidJoinToken(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" || $0 == "-" }
    }

    private static func parseCodeColonToken(_ candidate: String) -> (roomCode: String, joinToken: String)? {
        guard let colonIndex = candidate.firstIndex(of: ":") else { return nil }
        let code = String(candidate[candidate.startIndex..<colonIndex])
        let token = String(candidate[candidate.index(after: colonIndex)...])
        guard isValidRoomCode(code), isValidJoinToken(token) else { return nil }
        return (code.uppercased(), token)
    }

    private static func parseCodeHyphenToken(_ candidate: String) -> (roomCode: String, joinToken: String)? {
        let parts = candidate.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let code = String(parts[0])
        let token = String(parts[1])
        guard isValidRoomCode(code), isValidJoinToken(token) else { return nil }
        return (code.uppercased(), token)
    }

    private static func parseLineAsPair(_ line: String) -> (roomCode: String, joinToken: String)? {
        if line.contains(":") {
            return parseCodeColonToken(line)
        }
        if line.contains(where: { $0.isWhitespace }) {
            let tokens = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            guard tokens.count == 2 else { return nil }
            let code = tokens[0]
            let token = tokens[1]
            guard isValidRoomCode(code), isValidJoinToken(token) else { return nil }
            return (code.uppercased(), token)
        }
        return parseCodeHyphenToken(line)
    }

    private static func parseInviteURL(_ candidate: String) -> (roomCode: String, joinToken: String)? {
        guard let url = URL(string: candidate),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var roomCode: String?
        var joinToken: String?
        if let queryItems = components.queryItems {
            for item in queryItems {
                switch item.name.lowercased() {
                case "room", "roomcode", "code":
                    roomCode = item.value
                case "token", "jointoken", "invite", "invitecode":
                    joinToken = item.value
                default:
                    break
                }
            }
        }

        if roomCode == nil || joinToken == nil {
            let pathParts = components.path.split(separator: "/").map(String.init)
            let hostIsWatchParty = components.host?.lowercased() == "watchparty"
            if hostIsWatchParty, pathParts.count >= 2 {
                roomCode = roomCode ?? pathParts[0]
                joinToken = joinToken ?? pathParts[1]
            } else if let wpIndex = pathParts.firstIndex(where: { $0.lowercased() == "watchparty" }),
                      wpIndex + 2 < pathParts.count {
                roomCode = roomCode ?? pathParts[wpIndex + 1]
                joinToken = joinToken ?? pathParts[wpIndex + 2]
            } else if pathParts.count >= 2 {
                roomCode = roomCode ?? pathParts[pathParts.count - 2]
                joinToken = joinToken ?? pathParts[pathParts.count - 1]
            }
        }

        guard let roomCode, let joinToken, !roomCode.isEmpty, !joinToken.isEmpty else {
            return nil
        }
        return (roomCode.uppercased(), joinToken)
    }

    /// Builds a `donby://watchparty/<CODE>/<TOKEN>` deep link, appending `?relay=` only when a
    /// non-default relay URL is in use.
    public static func makeDeepLink(roomCode: String, joinToken: String, relayURL: String? = nil) -> String {
        var link = "donby://watchparty/\(roomCode)/\(joinToken)"
        if let relayURL, !relayURL.isEmpty, relayURL != WatchPartySettings.defaultRelayURL {
            let encoded = relayURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? relayURL
            link += "?relay=\(encoded)"
        }
        return link
    }

    /// Clean, emoji-free plain-text invite suitable for pasting into chat apps.
    public static func makeShareText(title: String?, roomCode: String, joinToken: String, relayURL: String? = nil) -> String {
        var lines: [String] = []
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(title)
        }
        lines.append(makeDeepLink(roomCode: roomCode, joinToken: joinToken, relayURL: relayURL))
        lines.append("\(roomCode):\(joinToken)")
        return lines.joined(separator: "\n")
    }

    /// `true` when `raw` fails to parse as a Universal Relay invite but looks like a legacy
    /// UHDNow native room code: an exact 8-character ASCII alphanumeric string.
    public static func looksLikeLegacyUHDCode(_ raw: String) -> Bool {
        guard parse(raw) == nil else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 8 else { return false }
        return trimmed.allSatisfy { ($0.isASCII && $0.isLetter) || $0.isNumber }
    }
}

/// Maps relay/network errors to consumer-friendly, localized Watch Party error strings.
public enum WatchPartyErrorFormatter {
    public static func localizedMessage(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return L10n.t("watchparty.error.timeout", "连接超时，请稍后重试")
            case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .dnsLookupFailed:
                return L10n.t("watchparty.error.network_unreachable", "无法连接观影房服务器，请检查网络连接")
            default:
                break
            }
        }

        let description = "\(error)".lowercased() + " " + error.localizedDescription.lowercased()

        if description.contains("room_not_found") || description.contains("404") {
            return L10n.t("watchparty.error.room_not_found", "Room not found.")
        }
        if description.contains("room_locked") || description.contains("room_full") || description.contains("403") || description.contains("423") {
            return L10n.t("watchparty.error.room_locked_or_full", "Room is locked or full.")
        }
        if description.contains("room_ended") || description.contains("410") {
            return L10n.t("watchparty.error.room_ended", "Room has ended.")
        }
        if description.contains("kicked") || description.contains("unauthorized") || description.contains("401") {
            return L10n.t("watchparty.error.kicked", "You were removed from the room.")
        }
        if description.contains("invalid_invite") {
            return L10n.t("watchparty.error.invalid_invite", "邀请码或链接格式无效")
        }

        return error.localizedDescription
    }
}

public enum WatchPartySettings {
    private static let defaults = UserDefaults.standard

    public static let customRelayURLKey = "donby.watchParty.customRelayURL.v1"
    public static let displayNameKey = "donby.watchParty.displayName.v1"
    public static let defaultControlModeKey = "donby.watchParty.defaultControlMode.v1"
    public static let pauseOnBufferingKey = "donby.watchParty.pauseOnBuffering.v1"
    private static let personalOffsetsKey = "donby.watchParty.personalOffsets.v1"
    private static let maxPersonalOffsetEntries = 32

    public static let defaultRelayURL = "https://watchparty.donnny.dpdns.org"

    public static var customRelayURL: String? {
        get { defaults.string(forKey: customRelayURLKey) }
        set { defaults.set(newValue, forKey: customRelayURLKey) }
    }

    public static var effectiveRelayURL: String {
        if let customRelayURL, !customRelayURL.isEmpty {
            return customRelayURL
        }
        return defaultRelayURL
    }

    public static var displayName: String? {
        get { defaults.string(forKey: displayNameKey) }
        set { defaults.set(newValue, forKey: displayNameKey) }
    }

    public static var defaultControlMode: WatchPartyControlMode {
        get {
            guard let raw = defaults.string(forKey: defaultControlModeKey),
                  let mode = WatchPartyControlMode(rawValue: raw) else {
                return .shared
            }
            return mode
        }
        set { defaults.set(newValue.rawValue, forKey: defaultControlModeKey) }
    }

    public static var pauseOnBuffering: Bool {
        get {
            if defaults.object(forKey: pauseOnBufferingKey) == nil {
                return true
            }
            return defaults.bool(forKey: pauseOnBufferingKey)
        }
        set { defaults.set(newValue, forKey: pauseOnBufferingKey) }
    }

    public static let preferJellyfinSyncPlayKey = "donby.watchParty.preferJellyfinSyncPlay.v1"

    /// Canonical source of truth for whether the UI should prefer native Jellyfin SyncPlay over
    /// the Universal Relay backend when connected to a Jellyfin server. Defaults to `false`.
    public static var preferJellyfinSyncPlay: Bool {
        get { defaults.bool(forKey: preferJellyfinSyncPlayKey) }
        set { defaults.set(newValue, forKey: preferJellyfinSyncPlayKey) }
    }

    /// Resolves the display name to show other members: a saved override wins, then the
    /// connected server's username, then the supplied localized guest fallback. Never derives
    /// from the machine's hostname/computer name.
    public static func resolveDisplayName(savedName: String?, serverUsername: String?, guestFallback: String) -> String {
        if let savedName, !savedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return savedName
        }
        if let serverUsername, !serverUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return serverUsername
        }
        return guestFallback
    }

    /// Per-room personal A/V sync offset (seconds), persisted across reconnects/relaunches.
    public static func personalOffset(for roomCode: String) -> Double {
        guard let raw = defaults.dictionary(forKey: personalOffsetsKey) as? [String: Double] else { return 0 }
        return raw[roomCode] ?? 0
    }

    public static func setPersonalOffset(_ offset: Double, for roomCode: String) {
        let clamped = max(-30.0, min(30.0, offset))
        var raw = (defaults.dictionary(forKey: personalOffsetsKey) as? [String: Double]) ?? [:]
        raw[roomCode] = clamped
        if raw.count > maxPersonalOffsetEntries {
            let overflow = raw.count - maxPersonalOffsetEntries
            for key in raw.keys.prefix(overflow) where key != roomCode {
                raw.removeValue(forKey: key)
            }
        }
        defaults.set(raw, forKey: personalOffsetsKey)
    }
}
