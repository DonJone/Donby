import Foundation

// MARK: - Core Danmaku Domain Models

public struct DanmakuComment: Identifiable, Equatable, Sendable {
    public let id: String
    public let timeSeconds: Double
    /// 1/2/3 = scrolling, 4 = bottom static, 5 = top static
    public let mode: Int
    public let colorRGB: UInt32
    public let text: String

    public init(id: String, timeSeconds: Double, mode: Int, colorRGB: UInt32, text: String) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.mode = mode
        self.colorRGB = colorRGB
        self.text = text
    }

    public var isStatic: Bool {
        mode == 4 || mode == 5
    }

    public var isBottom: Bool {
        mode == 4
    }

    public var isTop: Bool {
        mode == 5
    }
}

public struct DanmakuAnimeMatch: Identifiable, Equatable, Sendable {
    public var id: String { "\(animeId)-\(episodeId ?? 0)" }
    public let animeId: Int
    public let animeTitle: String
    public let episodeId: Int?
    public let episodeTitle: String?
    public let typeDescription: String?
    public let platform: DanmakuPlatform?

    public init(
        animeId: Int,
        animeTitle: String,
        episodeId: Int? = nil,
        episodeTitle: String? = nil,
        typeDescription: String? = nil,
        platform: DanmakuPlatform? = nil
    ) {
        self.animeId = animeId
        self.animeTitle = animeTitle
        self.episodeId = episodeId
        self.episodeTitle = episodeTitle
        self.typeDescription = typeDescription
        self.platform = platform
    }
}

public struct DanmakuEpisodeOption: Identifiable, Equatable, Sendable {
    public var id: Int { episodeId }
    public let episodeId: Int
    public let episodeTitle: String
    public let platform: DanmakuPlatform?

    public init(episodeId: Int, episodeTitle: String, platform: DanmakuPlatform? = nil) {
        self.episodeId = episodeId
        self.episodeTitle = episodeTitle
        self.platform = platform
    }
}

public final class DanmakuTrack: @unchecked Sendable {
    private static let lock = NSLock()
    private static var nextRevision: UInt64 = 1

    public let revision: UInt64
    public let title: String
    public let sourceName: String
    public let sourceId: String
    public let comments: [DanmakuComment]

    public init(
        title: String,
        sourceName: String = "",
        sourceId: String = "",
        comments: [DanmakuComment]
    ) {
        Self.lock.lock()
        let rev = Self.nextRevision
        Self.nextRevision &+= 1
        Self.lock.unlock()

        self.revision = rev
        self.title = title
        self.sourceName = sourceName
        self.sourceId = sourceId
        self.comments = comments
    }
}

// MARK: - Danmaku API Source Configuration

public enum DanmakuSourceScope: Codable, Equatable, Hashable, Sendable {
    case global
    case server(serverId: String)

    public var isGlobal: Bool {
        if case .global = self { return true }
        return false
    }

    public var boundServerId: String? {
        if case .server(let serverId) = self { return serverId }
        return nil
    }

    public func matches(serverId: String) -> Bool {
        switch self {
        case .global:
            return true
        case .server(let targetId):
            return !targetId.isEmpty && targetId == serverId
        }
    }
}

public struct DanmakuSourceConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var baseURL: String
    public var authToken: String
    public var authHeaderName: String
    public var isEnabled: Bool
    public var scope: DanmakuSourceScope
    public var isBuiltIn: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        baseURL: String,
        authToken: String = "",
        authHeaderName: String = "",
        isEnabled: Bool = true,
        scope: DanmakuSourceScope = .global,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.authToken = authToken
        self.authHeaderName = authHeaderName
        self.isEnabled = isEnabled
        self.scope = scope
        self.isBuiltIn = isBuiltIn
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, authToken, authHeaderName, isEnabled, scope, isBuiltIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? L10n.t("danmaku.source.customDefaultName", "自定义弹幕 API")
        self.baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        self.authToken = try c.decodeIfPresent(String.self, forKey: .authToken) ?? ""
        self.authHeaderName = try c.decodeIfPresent(String.self, forKey: .authHeaderName) ?? ""
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.scope = try c.decodeIfPresent(DanmakuSourceScope.self, forKey: .scope) ?? .global
        self.isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }

    public var normalizedBaseURL: String? {
        DanmakuEndpointNormalizer.normalizeBaseURL(baseURL)
    }

    public var maskedDisplayURL: String {
        DanmakuEndpointNormalizer.maskedDisplayURL(baseURL)
    }
}

// MARK: - Danmaku Style & Filtering Settings

public enum DanmakuFontFamily: String, CaseIterable, Codable, Identifiable, Sendable {
    case pingFang = "pingfang"
    case yuanTi = "yuanti"
    case heiTi = "heiti"
    case system = "system"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pingFang: return L10n.t("danmaku.font.pingFang", "苹方-简")
        case .yuanTi: return L10n.t("danmaku.font.yuanTi", "圆体-简")
        case .heiTi: return L10n.t("danmaku.font.heiTi", "黑体-简")
        case .system: return L10n.t("danmaku.font.system", "系统默认")
        }
    }
}

public enum DanmakuFontWeight: String, CaseIterable, Codable, Identifiable, Sendable {
    case regular = "regular"
    case medium = "medium"
    case semibold = "semibold"
    case bold = "bold"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .regular: return L10n.t("danmaku.weight.regular", "常规")
        case .medium: return L10n.t("danmaku.weight.medium", "中等")
        case .semibold: return L10n.t("danmaku.weight.semibold", "半粗")
        case .bold: return L10n.t("danmaku.weight.bold", "粗体")
        }
    }
}

public enum DanmakuDisplayArea: String, CaseIterable, Codable, Identifiable, Sendable {
    case quarter = "quarter"
    case half = "half"
    case threeQuarters = "threeQuarters"
    case full = "full"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .quarter: return L10n.t("danmaku.area.quarter", "1/4 屏")
        case .half: return L10n.t("danmaku.area.half", "半屏")
        case .threeQuarters: return L10n.t("danmaku.area.threeQuarters", "3/4 屏")
        case .full: return L10n.t("danmaku.area.full", "全屏")
        }
    }

    public var heightFraction: Double {
        switch self {
        case .quarter: return 0.28
        case .half: return 0.50
        case .threeQuarters: return 0.72
        case .full: return 0.90
        }
    }
}

public struct DanmakuStyleSettings: Codable, Equatable, Sendable {
    public var fontFamily: DanmakuFontFamily
    public var fontWeight: DanmakuFontWeight
    public var fontSize: Double
    public var opacity: Double
    public var speed: Double
    public var displayArea: DanmakuDisplayArea
    public var strokeStrength: Double
    public var shadowEnabled: Bool
    public var maxConcurrent: Int
    public var showTop: Bool
    public var showBottom: Bool
    public var showColor: Bool

    public static let minSpeed: Double = 0.2
    public static let maxSpeed: Double = 1.8
    public static let baseScrollDuration: Double = 9.4

    public static let `default` = DanmakuStyleSettings()

    public init(
        fontFamily: DanmakuFontFamily = .pingFang,
        fontWeight: DanmakuFontWeight = .medium,
        fontSize: Double = 21.0,
        opacity: Double = 0.86,
        speed: Double = 1.0,
        displayArea: DanmakuDisplayArea = .half,
        strokeStrength: Double = 1.0,
        shadowEnabled: Bool = true,
        maxConcurrent: Int = 40,
        showTop: Bool = true,
        showBottom: Bool = true,
        showColor: Bool = true
    ) {
        self.fontFamily = fontFamily
        self.fontWeight = fontWeight
        self.fontSize = fontSize
        self.opacity = opacity
        self.speed = speed
        self.displayArea = displayArea
        self.strokeStrength = strokeStrength
        self.shadowEnabled = shadowEnabled
        self.maxConcurrent = maxConcurrent
        self.showTop = showTop
        self.showBottom = showBottom
        self.showColor = showColor
    }

    private enum CodingKeys: String, CodingKey {
        case fontFamily, fontWeight, fontSize, opacity, speed, displayArea
        case strokeStrength, shadowEnabled, maxConcurrent
        case showTop, showBottom, showColor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fontFamily = try c.decodeIfPresent(DanmakuFontFamily.self, forKey: .fontFamily) ?? .pingFang
        self.fontWeight = try c.decodeIfPresent(DanmakuFontWeight.self, forKey: .fontWeight) ?? .medium
        self.fontSize = min(36, max(14, try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 21.0))
        self.opacity = min(1.0, max(0.2, try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.86))
        self.speed = min(Self.maxSpeed, max(Self.minSpeed, try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1.0))
        self.displayArea = try c.decodeIfPresent(DanmakuDisplayArea.self, forKey: .displayArea) ?? .half
        self.strokeStrength = min(2.0, max(0.0, try c.decodeIfPresent(Double.self, forKey: .strokeStrength) ?? 1.0))
        self.shadowEnabled = try c.decodeIfPresent(Bool.self, forKey: .shadowEnabled) ?? true
        self.maxConcurrent = min(80, max(12, try c.decodeIfPresent(Int.self, forKey: .maxConcurrent) ?? 40))
        self.showTop = try c.decodeIfPresent(Bool.self, forKey: .showTop) ?? true
        self.showBottom = try c.decodeIfPresent(Bool.self, forKey: .showBottom) ?? true
        self.showColor = try c.decodeIfPresent(Bool.self, forKey: .showColor) ?? true
    }

    public var clampedSpeed: Double {
        min(Self.maxSpeed, max(Self.minSpeed, speed))
    }

    public var scrollDuration: Double {
        Self.baseScrollDuration / clampedSpeed
    }

    public var isDefault: Bool {
        self == .default
    }
}

// MARK: - Endpoint Normalization & Redaction

public enum DanmakuEndpointNormalizer {
    /// Normalizes a user-supplied DandanPlay v2 compatible base URL.
    /// Accepts `https://host`, `https://host/token`, `https://host/api/v2`, `host/token/api/v2/`, etc.,
    /// and returns a clean root without trailing `/` or duplicated `/api/v2`.
    public static func normalizeBaseURL(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }

        comps.query = nil
        comps.fragment = nil

        var path = comps.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        let lowerPath = path.lowercased()
        if lowerPath.hasSuffix("/api/v2") {
            path.removeLast("/api/v2".count)
        } else if lowerPath.hasSuffix("/api") {
            // Preserve custom prefixes like /api unless explicitly /api/v2
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        comps.percentEncodedPath = path

        guard var normalized = comps.url?.absoluteString else { return nil }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Builds a DandanPlay v2 endpoint URL from a normalized base URL and relative v2 path (e.g. "search/anime").
    public static func endpointURL(baseURL: String, v2Path: String, queryItems: [URLQueryItem] = []) -> URL? {
        guard let normalized = normalizeBaseURL(baseURL) else { return nil }
        let cleanRel = v2Path.hasPrefix("/") ? String(v2Path.dropFirst()) : v2Path
        guard var comps = URLComponents(string: "\(normalized)/api/v2/\(cleanRel)") else { return nil }
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return comps.url
    }

    /// Returns a privacy-friendly display string that masks path tokens (e.g. `https://host/••••••`).
    public static func maskedDisplayURL(_ raw: String) -> String {
        guard let normalized = normalizeBaseURL(raw),
              let url = URL(string: normalized),
              let scheme = url.scheme,
              let host = url.host else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let portStr = url.port.map { ":\($0)" } ?? ""
        let pathComponents = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if pathComponents.isEmpty {
            return "\(scheme)://\(host)\(portStr)"
        }
        let maskedSegments = pathComponents.map { seg -> String in
            let lower = seg.lowercased()
            if lower == "api" || lower == "v1" || lower == "v2" || lower == "danmu" || lower == "danmaku" {
                return seg
            }
            if seg.count >= 6 {
                return "••••••"
            }
            return seg
        }
        return "\(scheme)://\(host)\(portStr)/\(maskedSegments.joined(separator: "/"))"
    }
}

// MARK: - Comment Parsers (DandanPlay v2 & Local Bilibili XML)

public enum DanmakuCommentParser {
    /// Parses a DandanPlay v2 comment tuple (`cid`, `p`, `m`).
    public static func parseDandanPlayComment(
        cid: Int64?,
        p: String?,
        m: String?,
        fallbackIndex: Int
    ) -> DanmakuComment? {
        guard let text = m?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              let p else { return nil }
        let parts = p.split(separator: ",")
        guard let time = parts.first.flatMap({ Double($0) }), time.isFinite, time >= 0 else { return nil }
        let rawMode = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        let normalizedMode: Int = (rawMode == 4 || rawMode == 5) ? rawMode : 1
        let rawColor = parts.count > 2 ? (UInt32(parts[2]) ?? 0xFFFFFF) : 0xFFFFFF
        let id = cid.map(String.init) ?? "fallback-\(fallbackIndex)"
        return DanmakuComment(
            id: id,
            timeSeconds: time,
            mode: normalizedMode,
            colorRGB: rawColor & 0xFFFFFF,
            text: text
        )
    }

    /// Parses a standard Bilibili / DandanPlay `.xml` danmaku file (`<d p="time,mode,size,color,...">text</d>`).
    public static func parseBilibiliXML(_ data: Data) -> [DanmakuComment] {
        let xmlString: String
        if let utf8 = String(data: data, encoding: .utf8) {
            xmlString = utf8
        } else if let gbk = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))) {
            xmlString = gbk
        } else {
            return []
        }

        let pattern = #"<d\s+[^>]*p="([^"]+)"[^>]*>([\s\S]*?)</d>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsStr = xmlString as NSString
        let matches = regex.matches(in: xmlString, range: NSRange(location: 0, length: nsStr.length))
        var comments: [DanmakuComment] = []
        comments.reserveCapacity(min(matches.count, 16_000))

        for (idx, match) in matches.enumerated() where match.numberOfRanges >= 3 {
            let pAttr = nsStr.substring(with: match.range(at: 1))
            let rawText = nsStr.substring(with: match.range(at: 2))
            let decodedText = unescapeXMLEntities(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decodedText.isEmpty else { continue }

            let parts = pAttr.split(separator: ",")
            guard let time = parts.first.flatMap({ Double($0) }), time.isFinite, time >= 0 else { continue }
            let rawMode = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            let normalizedMode: Int = (rawMode == 4 || rawMode == 5) ? rawMode : 1
            // Bilibili XML format: p = "time,mode,fontSize,color,timestamp,pool,userHash,rowId"
            let rawColor: UInt32
            if parts.count > 3, let bilibiliColor = UInt32(parts[3]) {
                rawColor = bilibiliColor
            } else if parts.count > 2, let ddColor = UInt32(parts[2]), ddColor > 255 {
                rawColor = ddColor
            } else {
                rawColor = 0xFFFFFF
            }
            comments.append(
                DanmakuComment(
                    id: "xml-\(idx)",
                    timeSeconds: time,
                    mode: normalizedMode,
                    colorRGB: rawColor & 0xFFFFFF,
                    text: decodedText
                )
            )
        }
        comments.sort { $0.timeSeconds < $1.timeSeconds }
        return comments
    }

    private static func unescapeXMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        let replacements: [(String, String)] = [
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&nbsp;", " "),
            ("&amp;", "&")
        ]
        for (entity, replacement) in replacements {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }
}

// MARK: - Optional Built-In Danmaku Source Extension Point

/// Optional plugins can register a built-in managed danmaku source provider
/// without introducing any compile-time dependency into core player or network layers.
public protocol DonbyDanmakuBuiltInSourceProvider: Sendable {
    var providerId: String { get }
    func builtInDanmakuSource(for server: EmbyServerConfig) -> DanmakuSourceConfig?
}

public final class DonbyDanmakuSourceRegistry: @unchecked Sendable {
    public static let shared = DonbyDanmakuSourceRegistry()

    private let lock = NSLock()
    private var providers: [String: any DonbyDanmakuBuiltInSourceProvider] = [:]

    private init() {}

    public func register(_ provider: any DonbyDanmakuBuiltInSourceProvider) {
        lock.lock()
        providers[provider.providerId] = provider
        lock.unlock()
    }

    public func unregister(providerId: String) {
        lock.lock()
        providers.removeValue(forKey: providerId)
        lock.unlock()
    }

    public func builtInSources(for server: EmbyServerConfig) -> [DanmakuSourceConfig] {
        lock.lock()
        let snapshot = Array(providers.values)
        lock.unlock()
        return snapshot
            .sorted { $0.providerId < $1.providerId }
            .compactMap { $0.builtInDanmakuSource(for: server) }
    }

    /// Resolves effective ordered danmaku sources for a playback server:
    /// 1. Enabled server-scoped custom sources matching `server.serverId`
    /// 2. Built-in managed sources provided by active service plugins
    /// 3. Enabled global custom sources
    public func effectiveSources(
        for server: EmbyServerConfig,
        customSources: [DanmakuSourceConfig]
    ) -> [DanmakuSourceConfig] {
        let serverScoped = customSources.filter {
            $0.isEnabled && !$0.scope.isGlobal && $0.scope.matches(serverId: server.serverId)
        }
        let builtIns = builtInSources(for: server).filter(\.isEnabled)
        let globalCustom = customSources.filter {
            $0.isEnabled && $0.scope.isGlobal
        }
        return serverScoped + builtIns + globalCustom
    }
}
