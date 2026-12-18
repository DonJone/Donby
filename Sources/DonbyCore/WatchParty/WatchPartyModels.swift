import Foundation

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

    public init(
        serverFingerprint: String? = nil,
        itemId: String? = nil,
        providerIds: [String: String] = [:],
        seriesName: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        title: String,
        runtimeTicks: Int64? = nil,
        localFilename: String? = nil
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
}

public struct WatchPartyMember: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var role: WatchPartyRole
    public var isBuffering: Bool
    public var positionSeconds: Double
    public var driftMs: Int
    public var isConnected: Bool

    public init(
        id: String,
        displayName: String,
        role: WatchPartyRole,
        isBuffering: Bool = false,
        positionSeconds: Double = 0,
        driftMs: Int = 0,
        isConnected: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.isBuffering = isBuffering
        self.positionSeconds = positionSeconds
        self.driftMs = driftMs
        self.isConnected = isConnected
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
    public static func parse(_ raw: String) -> (roomCode: String, joinToken: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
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
                if pathParts.count >= 2 {
                    roomCode = roomCode ?? pathParts[pathParts.count - 2]
                    joinToken = joinToken ?? pathParts[pathParts.count - 1]
                }
            }
            if let roomCode, let joinToken, !roomCode.isEmpty, !joinToken.isEmpty {
                return (roomCode.uppercased(), joinToken)
            }
        }

        let separators = CharacterSet(charactersIn: "-: ")
        let parts = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        if parts.count >= 2 {
            return (parts[0].uppercased(), parts[1])
        }

        return nil
    }
}

public enum WatchPartySettings {
    private static let defaults = UserDefaults.standard

    public static let customRelayURLKey = "donby.watchParty.customRelayURL.v1"
    public static let displayNameKey = "donby.watchParty.displayName.v1"
    public static let defaultControlModeKey = "donby.watchParty.defaultControlMode.v1"
    public static let pauseOnBufferingKey = "donby.watchParty.pauseOnBuffering.v1"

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
}
