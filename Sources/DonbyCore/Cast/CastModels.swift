import Foundation

public enum CastProtocolKind: String, Codable, Sendable, Hashable, CaseIterable {
    case airPlayV1
    case airPlayV2
    case dlna

    public var badgeTitle: String {
        switch self {
        case .airPlayV1:
            return "AirPlay"
        case .airPlayV2:
            return "AirPlay 2"
        case .dlna:
            return "DLNA"
        }
    }

    public var priorityRank: Int {
        switch self {
        case .airPlayV1:
            return 0
        case .airPlayV2:
            return 1
        case .dlna:
            return 2
        }
    }
}

public struct CastDeviceCapability: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let video = CastDeviceCapability(rawValue: 1 << 0)
    public static let hls = CastDeviceCapability(rawValue: 1 << 1)
    public static let seek = CastDeviceCapability(rawValue: 1 << 2)
    public static let volumeControl = CastDeviceCapability(rawValue: 1 << 3)
    public static let externalSubtitle = CastDeviceCapability(rawValue: 1 << 4)
    public static let mkvDirectPlay = CastDeviceCapability(rawValue: 1 << 5)
}

public struct CastDevice: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let protocolKind: CastProtocolKind
    public let host: String
    public let port: Int
    public let model: String?
    public let manufacturer: String?
    public let airPlayDeviceID: String?
    public let airPlaySrcVers: String?
    public let airPlayFeaturesRaw: String?
    public let dlnaControlURL: URL?
    public let dlnaRenderingControlURL: URL?
    public let capabilities: CastDeviceCapability

    public init(
        id: String,
        name: String,
        protocolKind: CastProtocolKind,
        host: String,
        port: Int,
        model: String? = nil,
        manufacturer: String? = nil,
        airPlayDeviceID: String? = nil,
        airPlaySrcVers: String? = nil,
        airPlayFeaturesRaw: String? = nil,
        dlnaControlURL: URL? = nil,
        dlnaRenderingControlURL: URL? = nil,
        capabilities: CastDeviceCapability = [.video, .seek]
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.host = host
        self.port = port
        self.model = model
        self.manufacturer = manufacturer
        self.airPlayDeviceID = airPlayDeviceID
        self.airPlaySrcVers = airPlaySrcVers
        self.airPlayFeaturesRaw = airPlayFeaturesRaw
        self.dlnaControlURL = dlnaControlURL
        self.dlnaRenderingControlURL = dlnaRenderingControlURL
        self.capabilities = capabilities
    }

    public var protocolBadge: String {
        protocolKind.badgeTitle
    }
}

public enum CastDeliveryMode: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case auto
    case directPassthrough
    case losslessRemux

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .auto:
            return "自动最优"
        case .directPassthrough:
            return "原画直通"
        case .losslessRemux:
            return "无损重封装"
        }
    }
}

public enum CastSessionPhase: Equatable, Sendable {
    case idle
    case connecting(deviceName: String)
    case buffering(deviceName: String)
    case playing(deviceName: String)
    case paused(deviceName: String)
    case stopped
    case failed(message: String)

    public var isActive: Bool {
        switch self {
        case .connecting, .buffering, .playing, .paused:
            return true
        case .idle, .stopped, .failed:
            return false
        }
    }
}

public struct CastRemoteStatus: Equatable, Sendable {
    public var isPlaying: Bool
    public var isBuffering: Bool
    public var isEnded: Bool
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var volume: Float?
    public var rate: Double

    public static let empty = CastRemoteStatus()

    public init(
        isPlaying: Bool = false,
        isBuffering: Bool = false,
        isEnded: Bool = false,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        volume: Float? = nil,
        rate: Double = 0
    ) {
        self.isPlaying = isPlaying
        self.isBuffering = isBuffering
        self.isEnded = isEnded
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.volume = volume
        self.rate = rate
    }
}

public struct CastMediaDescriptor: Sendable, Equatable {
    public let itemId: String
    public let title: String
    public let subtitle: String?
    public let artworkURL: URL?
    public let durationSeconds: Double
    public let containerExtension: String
    public let videoCodec: String?
    public let audioCodec: String?
    public let startPositionSeconds: Double
    public let preferredAudioStreamIndex: Int?

    public init(
        itemId: String,
        title: String,
        subtitle: String? = nil,
        artworkURL: URL? = nil,
        durationSeconds: Double,
        containerExtension: String,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        startPositionSeconds: Double = 0,
        preferredAudioStreamIndex: Int? = nil
    ) {
        self.itemId = itemId
        self.title = title
        self.subtitle = subtitle
        self.artworkURL = artworkURL
        self.durationSeconds = durationSeconds
        self.containerExtension = containerExtension
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.startPositionSeconds = startPositionSeconds
        self.preferredAudioStreamIndex = preferredAudioStreamIndex
    }

    public var mimeType: String {
        CastMimeTypes.mimeType(forExtension: containerExtension)
    }
}

public struct CastSubtitleAsset: Sendable, Equatable {
    public let title: String
    public let language: String
    public let webVTTData: Data
    public let srtData: Data?
    public let assData: Data?

    public init(
        title: String,
        language: String,
        webVTTData: Data,
        srtData: Data? = nil,
        assData: Data? = nil
    ) {
        self.title = title
        self.language = language
        self.webVTTData = webVTTData
        self.srtData = srtData
        self.assData = assData
    }
}

public enum CastRouteDecision: Equatable, Sendable {
    case directRange(mimeType: String, fileExtension: String)
    case losslessFragmentedMP4(transcodeAudioToAAC: Bool)
    case losslessHLS(transcodeAudioToAAC: Bool)
    case burnedInSubtitleTS(maxHeight: Int)

    public var isContinuousRemuxStream: Bool {
        switch self {
        case .losslessFragmentedMP4, .burnedInSubtitleTS:
            return true
        case .directRange, .losslessHLS:
            return false
        }
    }

    public var displaySummary: String {
        switch self {
        case .directRange:
            return "原画直通"
        case .losslessFragmentedMP4(transcodeAudioToAAC: false):
            return "无损 fMP4 直出 (原音轨)"
        case .losslessFragmentedMP4(transcodeAudioToAAC: true):
            return "无损 fMP4 直出 (视频原画 · 音频转 AAC)"
        case .losslessHLS(transcodeAudioToAAC: false):
            return "无损封装 HLS (原音轨直出)"
        case .losslessHLS(transcodeAudioToAAC: true):
            return "无损封装 HLS (视频原画 · 音频转 AAC)"
        case .burnedInSubtitleTS(let maxHeight):
            return "实时硬压字幕 (VT \(maxHeight)p)"
        }
    }
}

public enum CastMimeTypes {
    public static func normalizedExtension(from containerOrPath: String) -> String {
        let trimmed = containerOrPath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }

        if trimmed.hasPrefix("video/") || trimmed.hasPrefix("application/") {
            switch trimmed {
            case "video/mp4":
                return "mp4"
            case "video/quicktime":
                return "mov"
            case "video/x-matroska":
                return "mkv"
            case "video/mp2t":
                return "ts"
            case "video/webm":
                return "webm"
            case "application/vnd.apple.mpegurl", "application/x-mpegurl":
                return "m3u8"
            case "video/x-msvideo":
                return "avi"
            case "video/x-flv":
                return "flv"
            default:
                break
            }
        }

        if trimmed.contains("://") || trimmed.contains("/") || trimmed.contains("\\") {
            let clean = stripQueryAndFragment(trimmed)
            let normalizedSlashes = clean.replacingOccurrences(of: "\\", with: "/")
            let lastComponent = normalizedSlashes.split(separator: "/").last.map(String.init) ?? ""
            guard let dotIndex = lastComponent.lastIndex(of: ".") else {
                return ""
            }
            let ext = String(lastComponent[lastComponent.index(after: dotIndex)...])
            return canonicalContainerAlias(ext)
        }

        if trimmed.contains(",") && !trimmed.contains(".") {
            let tokens = trimmed
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if tokens.contains("matroska") || tokens.contains("mkv") {
                return "mkv"
            }
            if tokens.contains("mp4") {
                return "mp4"
            }
            if tokens.contains("m4v") {
                return "m4v"
            }
            if tokens.contains("mov") || tokens.contains("quicktime") {
                return "mov"
            }
            if tokens.contains("m2ts") {
                return "m2ts"
            }
            if tokens.contains("mpegts") || tokens.contains("ts") {
                return "ts"
            }
            if tokens.contains("webm") {
                return "webm"
            }
            if tokens.contains("m3u8") || tokens.contains("hls") {
                return "m3u8"
            }
            if tokens.contains("avi") {
                return "avi"
            }
            if tokens.contains("flv") {
                return "flv"
            }
            return canonicalContainerAlias(tokens.first ?? "")
        }

        let clean = stripQueryAndFragment(trimmed)
        if let dotIndex = clean.lastIndex(of: ".") {
            let ext = String(clean[clean.index(after: dotIndex)...])
            return canonicalContainerAlias(ext)
        }

        return canonicalContainerAlias(clean)
    }

    public static func mimeType(forExtension ext: String) -> String {
        let normalized = normalizedExtension(from: ext)
        switch normalized {
        case "mp4", "m4v":
            return "video/mp4"
        case "mov":
            return "video/quicktime"
        case "mkv":
            return "video/x-matroska"
        case "ts", "m2ts":
            return "video/mp2t"
        case "webm":
            return "video/webm"
        case "m3u8":
            return "application/vnd.apple.mpegurl"
        case "avi":
            return "video/x-msvideo"
        case "flv":
            return "video/x-flv"
        default:
            return "video/mp4"
        }
    }

    private static func stripQueryAndFragment(_ value: String) -> String {
        var end = value.endIndex
        if let q = value.firstIndex(of: "?") {
            end = min(end, q)
        }
        if let hash = value.firstIndex(of: "#") {
            end = min(end, hash)
        }
        return String(value[..<end])
    }

    private static func canonicalContainerAlias(_ raw: String) -> String {
        switch raw {
        case "matroska", "mk3d", "mks":
            return "mkv"
        case "mpegts", "mpeg-ts", "mts":
            return "ts"
        case "quicktime", "qt":
            return "mov"
        case "mpeg4", "mp4v":
            return "mp4"
        case "hls", "applehttp":
            return "m3u8"
        case "msvideo":
            return "avi"
        default:
            return raw
        }
    }
}

public enum CastRoutePlanner {
    public static func audioNeedsAACTranscode(
        audioCodec: String?,
        protocolKind: CastProtocolKind
    ) -> Bool {
        guard let raw = audioCodec?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let codec = raw.lowercased()

        if codec == "aac"
            || codec.hasPrefix("aac_")
            || codec == "mp4a"
            || codec.hasPrefix("mp4a.")
            || codec == "mp3"
            || codec.hasPrefix("mp3") {
            return false
        }

        if codec == "ac3"
            || codec == "eac3"
            || codec == "ec-3"
            || codec == "ac-3"
            || codec == "ec3" {
            return protocolKind == .airPlayV1
        }

        if codec.hasPrefix("dts")
            || codec == "dca"
            || codec == "truehd"
            || codec == "mlp"
            || codec == "flac"
            || codec == "opus"
            || codec == "vorbis"
            || codec.hasPrefix("pcm")
            || codec == "lpcm"
            || codec == "alac"
            || codec.hasPrefix("wma") {
            return true
        }

        return true
    }

    public static func plan(
        protocolKind: CastProtocolKind,
        containerExtension: String,
        videoCodec: String?,
        audioCodec: String?,
        deliveryMode: CastDeliveryMode,
        hasSubtitle: Bool,
        isLiveOrPlaylistSource: Bool = false
    ) -> CastRouteDecision {
        _ = videoCodec
        let ext = CastMimeTypes.normalizedExtension(from: containerExtension)
        let mime = CastMimeTypes.mimeType(forExtension: ext)

        if isLiveOrPlaylistSource {
            return .directRange(mimeType: mime, fileExtension: ext)
        }
        // Most DLNA TV renderers ignore DIDL-Lite/HTTP sidecar subtitles; burn in via VideoToolbox.
        if protocolKind == .dlna && hasSubtitle {
            return .burnedInSubtitleTS(maxHeight: 1080)
        }
        if deliveryMode == .directPassthrough {
            return .directRange(mimeType: mime, fileExtension: ext)
        }

        let needsAAC = audioNeedsAACTranscode(audioCodec: audioCodec, protocolKind: protocolKind)
        if deliveryMode == .losslessRemux {
            if protocolKind == .dlna {
                return .losslessFragmentedMP4(transcodeAudioToAAC: needsAAC)
            }
            return .losslessHLS(transcodeAudioToAAC: needsAAC)
        }

        switch protocolKind {
        case .dlna:
            let dlnaNativeMP4 = (ext == "mp4" || ext == "m4v" || ext == "mov")
            if dlnaNativeMP4 && !needsAAC {
                return .directRange(mimeType: mime, fileExtension: ext)
            }
            // Real-device verified on Android/Formovie DLNA: fragmented MP4 (hvc1/avc1 video copy)
            // natively plays H.264, HEVC 8-bit, and HEVC 10-bit HDR where HTTP MKV/HEVC-TS fail.
            return .losslessFragmentedMP4(transcodeAudioToAAC: needsAAC || ext != "mp4")

        case .airPlayV1, .airPlayV2:
            let airPlayDirectContainer = (ext == "mp4" || ext == "m4v" || ext == "mov")
            if airPlayDirectContainer && !needsAAC && !hasSubtitle {
                return .directRange(mimeType: mime, fileExtension: ext)
            }
            return .losslessHLS(transcodeAudioToAAC: needsAAC)
        }
    }
}
