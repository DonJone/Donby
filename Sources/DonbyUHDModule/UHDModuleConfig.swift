import Foundation
import DonbyCore
import DonbyNetwork

public enum UHDAuthFallbackKind: Sendable {
    case password
    case loginCode
    case token
}

public struct UHDResolvedLoginOutcome: Sendable {
    public let auth: UHDLoginResult
    public let baseURL: String
    public let host: String
    public let isHttps: Bool
    public let port: Int
    public let usedChinaOptimizedEndpoint: Bool

    public init(
        auth: UHDLoginResult,
        baseURL: String,
        host: String,
        isHttps: Bool,
        port: Int,
        usedChinaOptimizedEndpoint: Bool
    ) {
        self.auth = auth
        self.baseURL = baseURL
        self.host = host
        self.isHttps = isHttps
        self.port = port
        self.usedChinaOptimizedEndpoint = usedChinaOptimizedEndpoint
    }
}

public struct UHDResolvedTokenOutcome: Sendable {
    public let subscription: UHDSubscriptionInfo
    public let baseURL: String
    public let host: String
    public let isHttps: Bool
    public let port: Int
    public let usedChinaOptimizedEndpoint: Bool

    public init(
        subscription: UHDSubscriptionInfo,
        baseURL: String,
        host: String,
        isHttps: Bool,
        port: Int,
        usedChinaOptimizedEndpoint: Bool
    ) {
        self.subscription = subscription
        self.baseURL = baseURL
        self.host = host
        self.isHttps = isHttps
        self.port = port
        self.usedChinaOptimizedEndpoint = usedChinaOptimizedEndpoint
    }
}

/// Endpoint normalization, obfuscated bootstrap resolution, & line selection policy for the optional UHDNow module.
public enum UHDModuleEndpoints {
    private static let keystreamMask: [UInt8] = [0xA7, 0x5C, 0x91, 0x3E, 0xD4, 0x6B, 0x2F, 0x89]

    private static let encodedWebBase: [UInt8] = [
        0x82, 0x5A, 0x72, 0xF2, 0x46, 0x57, 0x2B, 0xF6,
        0xA5, 0xB1, 0x59, 0xF4, 0xA8, 0x2D, 0x18, 0x9F,
        0x55, 0xE9, 0x58, 0x51, 0x8A, 0x50
    ]

    private static let encodedPrimaryAPIBase: [UInt8] = [
        0xBC, 0xB0, 0x58, 0xAC, 0xA0, 0x7D, 0x51, 0xD0,
        0x4F, 0xF1, 0x15, 0x46, 0x8F, 0x11, 0x23, 0x7F,
        0x00, 0xDA, 0xF3, 0x7B, 0xAD, 0x74, 0xE1, 0x22
    ]

    private static let encodedFallbackAPIBase: [UInt8] = [
        0x7A, 0xF2, 0x1A, 0x6A, 0xEE, 0x3F, 0x93, 0x1E,
        0x0C, 0x6F, 0x98, 0x07, 0xCD, 0x99, 0xFA, 0x06,
        0xD5, 0x58, 0xBD, 0x25, 0x20
    ]

    private static func decodeBootstrap(_ bytes: [UInt8], salt: UInt8) -> String {
        var decoded = [UInt8](repeating: 0, count: bytes.count)
        let maskCount = keystreamMask.count
        for idx in bytes.indices {
            let streamByte = (salt &+ UInt8(truncatingIfNeeded: idx &* 37)) ^ keystreamMask[idx % maskCount]
            decoded[idx] = bytes[idx] ^ streamByte
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    public static var defaultWebBaseURL: String {
        decodeBootstrap(encodedWebBase, salt: 0x4D)
    }

    public static var defaultAPIBaseURLs: [String] {
        [
            decodeBootstrap(encodedPrimaryAPIBase, salt: 0x73),
            decodeBootstrap(encodedFallbackAPIBase, salt: 0xB5)
        ]
    }

    /// Returns `true` when `rawURL` matches one of the built-in obfuscated bootstrap endpoints,
    /// allowing UI editors to keep custom endpoint fields blank instead of exposing built-in routes.
    public static func isBuiltInEndpoint(_ rawURL: String?) -> Bool {
        guard let normalized = normalizedBaseURL(rawURL)?.lowercased() else { return false }
        let builtIns = (defaultAPIBaseURLs + [defaultWebBaseURL]).map { $0.lowercased() }
        return builtIns.contains(normalized)
    }

    public static func normalizedBaseURL(_ rawURL: String?) -> String? {
        let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        let normalized = ServerLineInfo.normalizeBaseURL(withScheme)
        return normalized.isEmpty ? nil : normalized
    }

    public static func candidateBaseURLs(customBaseURL: String?) -> [String] {
        if let normalized = normalizedBaseURL(customBaseURL) {
            return [normalized]
        }
        return defaultAPIBaseURLs
    }

    public static func isChinaOptimizedHost(_ rawURLOrHost: String) -> Bool {
        let lower = extractHost(from: rawURLOrHost).lowercased()
        guard !lower.isEmpty else { return false }
        if lower.hasPrefix("cn.") || lower.contains(".cn.") || lower.contains("-cn.") || lower.hasSuffix("-cn") {
            return true
        }
        if lower.hasPrefix("smart.") || lower.contains(".smart.") {
            return true
        }
        return false
    }

    public static func isChinaOptimizedLine(_ line: ServerLineInfo) -> Bool {
        if isChinaOptimizedHost(line.url) {
            return true
        }
        let lowerName = line.name.lowercased()
        let chineseOptimizedKeywords = [
            "中国", "优化", "直连", "大陆", "国内", "回国", "专线",
            "cn cdn", "smart", "china", "direct", "cn2", "iepl", "iplc", "bgp"
        ]
        return chineseOptimizedKeywords.contains { lowerName.contains($0) }
    }

    /// Picks the default playback line for a UHD account from server-returned `/playback/domains`:
    /// - If a China-optimized line is present (or the configured entry host is China-optimized),
    ///   selects the first matching China-optimized line.
    /// - Otherwise selects the first server-ordered playback line.
    public static func pickPreferredDefaultLine(
        from lines: [ServerLineInfo],
        loggedInBaseURL: String
    ) -> ServerLineInfo? {
        guard !lines.isEmpty else { return nil }
        let preferChina = isChinaOptimizedHost(loggedInBaseURL) || lines.contains(where: { isChinaOptimizedLine($0) })
        if preferChina, let chinaLine = lines.first(where: { isChinaOptimizedLine($0) }) {
            return chinaLine
        }
        return lines.first
    }

    public static func shouldFallbackToStandardEndpoint(
        after error: Error,
        authKind: UHDAuthFallbackKind
    ) -> Bool {
        if error is CancellationError {
            return false
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return false
            }
            if authKind == .loginCode {
                // Single-use 8-digit codes must not be retried after a request may have been sent/consumed.
                // Only pre-connection DNS/host/TLS failures can safely try a fallback endpoint.
                switch urlError.code {
                case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                     .secureConnectionFailed, .serverCertificateUntrusted,
                     .appTransportSecurityRequiresSecureConnection:
                    return true
                default:
                    return false
                }
            }
            return true
        }
        if let clientError = error as? EmbyClientError {
            switch clientError {
            case .httpStatus(let code, _):
                switch authKind {
                case .loginCode:
                    // Per client-authorization.md, 403/409/500/503 may occur AFTER the single-use code is consumed,
                    // and 401/429 must not retry the same code on another host. Only 404 (route missing) falls back.
                    return code == 404
                case .password, .token:
                    // Accounts without access to a primary endpoint may receive 401/403/404/429/5xx.
                    return code == 401 || code == 403 || code == 404 || code == 429 || code >= 500
                }
            case .unauthorized:
                return authKind != .loginCode
            case .invalidServerURL, .emptyToken, .noPlayableStream:
                return true
            case .decodingFailed:
                return authKind != .loginCode
            }
        }
        return authKind != .loginCode
    }

    public static func parseEndpointComponents(from baseURL: String) -> (host: String, isHttps: Bool, port: Int) {
        let normalized = ServerLineInfo.normalizeBaseURL(baseURL)
        let withScheme = normalized.contains("://") ? normalized : "https://\(normalized)"
        if let comps = URLComponents(string: withScheme), let host = comps.host, !host.isEmpty {
            let isHttps = (comps.scheme?.lowercased() ?? "https") != "http"
            let port = comps.port ?? (isHttps ? 443 : 80)
            return (host, isHttps, port)
        }
        return (extractHost(from: normalized), true, 443)
    }

    private static func extractHost(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://"), let host = URLComponents(string: trimmed)?.host {
            return host
        }
        let noPath = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        return noPath.split(separator: ":").first.map(String.init) ?? noPath
    }
}

/// Optional service provider implementation bridged into DonbyCore's DonbyMediaServiceRegistry.
public final class DonbyUHDServiceProvider: DonbyMediaServiceProvider, @unchecked Sendable {
    public static let shared = DonbyUHDServiceProvider()
    public let serverType: ServerType = .uhdNative

    private init() {}

    public func fetchItemDetail(server: EmbyServerConfig, item: EmbyItem) async throws -> EmbyItem {
        try await UHDStreamClient.shared.fetchItemDetail(server: server, item: item)
    }

    public func resolvePlaybackResource(
        server: EmbyServerConfig,
        item: EmbyItem,
        preferredSourceId: String?,
        preferredPreset: PreferredVersionPreset,
        enable302Cache: Bool
    ) async throws -> ResolvedPlaybackResource {
        try await UHDStreamClient.shared.resolvePlaybackResource(
            server: server,
            item: item,
            preferredSourceId: preferredSourceId,
            preferredPreset: preferredPreset,
            enable302Cache: enable302Cache
        )
    }

    public func fetchSeasons(server: EmbyServerConfig, tvId: String) async throws -> [EmbyItem] {
        try await UHDStreamClient.shared.fetchSeasons(server: server, tvId: tvId)
    }

    public func fetchSeasonEpisodes(
        server: EmbyServerConfig,
        tvId: String,
        seasonId: String,
        seasonNumber: Int?,
        seriesName: String?
    ) async throws -> [EmbyItem] {
        try await UHDStreamClient.shared.fetchSeasonEpisodes(
            server: server,
            tvId: tvId,
            seasonId: seasonId,
            seasonNumber: seasonNumber,
            seriesName: seriesName
        ).items
    }

    public func search(server: EmbyServerConfig, query: String, limit: Int) async throws -> (items: [EmbyItem], truncated: Bool) {
        let mode = UHDLibraryMode.persistedMode(for: server.id)
        return try await UHDStreamClient.shared.searchWithMeta(server: server, query: query, limit: limit, mode: mode)
    }

    public func searchByTmdbId(server: EmbyServerConfig, tmdbId: Int, mediaType: String?) async -> [EmbyItem] {
        (try? await UHDStreamClient.shared.searchWithMeta(
            server: server,
            query: "",
            tmdbId: tmdbId,
            mediaType: mediaType ?? "movie"
        ).items) ?? []
    }

    public func prewarmPlayback(server: EmbyServerConfig, item: EmbyItem?) async {
        async let domainWarmTask = UHDStreamClient.shared.prewarmPlaybackDomain(server: server)
        async let assetWarmTask: Void = {
            guard let item, !item.isSeries else { return }
            _ = try? await UHDStreamClient.shared.fetchAssetMediaSources(server: server, item: item)
        }()
        _ = await (domainWarmTask, assetWarmTask)
    }

    public func prewarmEdgeRoutes(server: EmbyServerConfig) async -> [URL] {
        if let edgeURL = await UHDStreamClient.shared.prewarmPlaybackDomain(server: server) {
            return [edgeURL]
        }
        return []
    }

    public func invalidateCaches(serverId: UUID) async {
        await UHDStreamClient.shared.invalidateResolvedDomainCache(serverId: serverId)
        PlaybackIntentCoordinator.shared.invalidateServer(serverId)
    }

    public func reportPlayback(
        server: EmbyServerConfig,
        kind: DonbyPlaybackReportKind,
        item: EmbyItem,
        assetId: String,
        positionSeconds: Double
    ) async {
        let uhdKind: UHDStreamClient.PlaybackReportKind = switch kind {
        case .progress: .progress
        case .stopped: .stopped
        case .finished: .finished
        }
        await UHDStreamClient.shared.reportPlayback(
            server: server,
            kind: uhdKind,
            item: item,
            assetId: assetId,
            positionSeconds: positionSeconds
        )
    }

    public func setFavorite(server: EmbyServerConfig, item: EmbyItem, isFavorite: Bool) async throws {
        try await UHDStreamClient.shared.setFavorite(server: server, item: item, isFavorite: isFavorite)
    }

    public func setPlayed(server: EmbyServerConfig, item: EmbyItem, isPlayed: Bool) async throws {
        try await UHDStreamClient.shared.setPlayed(server: server, item: item, isPlayed: isPlayed)
    }

    public func pingLine(server: EmbyServerConfig, line: ServerLineInfo?) async -> Int? {
        await UHDStreamClient.shared.pingLine(server: server, line: line)
    }

    public func fetchPersonProfile(server: EmbyServerConfig, personId: String) async throws -> DonbyPersonProfile? {
        let d = try await UHDStreamClient.shared.fetchPersonDetail(server: server, personId: personId)
        return DonbyPersonProfile(
            id: d.id,
            name: d.name,
            overview: nil,
            tmdbId: d.tmdbId,
            imdbId: d.imdbId,
            imageURL: d.imageURL,
            primaryImageTag: nil,
            isFavorite: d.favorite,
            supportsFavorite: true
        )
    }

    public func fetchPersonWorks(
        server: EmbyServerConfig,
        personId: String,
        mediaType: String?,
        sortBy: String,
        limit: Int,
        cursor: String?
    ) async throws -> DonbyPersonWorksPage {
        let uhdSortBy: String = switch sortBy {
        case "date_added": "asset_updated_at"
        case "rating", "title", "hot", "release_date", "asset_updated_at": sortBy
        default: "release_date"
        }
        let sortOrder = (uhdSortBy == "title") ? "asc" : "desc"
        let page = try await UHDStreamClient.shared.fetchPersonWorks(
            server: server,
            personId: personId,
            mediaType: mediaType,
            sortBy: uhdSortBy,
            sortOrder: sortOrder,
            limit: limit,
            cursor: cursor
        )
        let hasMore = (page.nextCursor?.isEmpty == false)
        return DonbyPersonWorksPage(
            items: page.items,
            totalCount: nil,
            nextCursor: page.nextCursor,
            hasMore: hasMore
        )
    }

    public func setPersonFavorite(server: EmbyServerConfig, personId: String, isFavorite: Bool) async throws -> Bool {
        try await UHDStreamClient.shared.setPersonFavorite(server: server, personId: personId, isFavorite: isFavorite)
        return true
    }
}

/// Built-in managed danmaku source provider for active UHDNow servers.
public final class DonbyUHDDanmakuBuiltInSourceProvider: DonbyDanmakuBuiltInSourceProvider, Sendable {
    public static let shared = DonbyUHDDanmakuBuiltInSourceProvider()
    public let providerId: String = "uhd-managed-danmaku"

    private init() {}

    public func builtInDanmakuSource(for server: EmbyServerConfig) -> DanmakuSourceConfig? {
        guard server.type == .uhdNative, !server.accessToken.isEmpty else { return nil }
        var cleanOrigin = server.activeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanOrigin.hasSuffix("/") { cleanOrigin.removeLast() }
        guard !cleanOrigin.isEmpty else { return nil }
        let encodedToken = server.accessToken.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? server.accessToken
        return DanmakuSourceConfig(
            id: "builtin-uhd-\(server.serverId)",
            name: L10n.t("uhd.danmaku.builtinSourceName", "UHDNow 内置弹幕"),
            baseURL: "\(cleanOrigin)/api/v1/danmu/\(encodedToken)",
            authToken: "",
            authHeaderName: "",
            isEnabled: true,
            scope: .server(serverId: server.serverId),
            isBuiltIn: true
        )
    }
}

/// Lifecycle entry point for installing / uninstalling the optional UHDNow module at runtime.
public enum DonbyUHDModule {
    public static func install() {
        DonbyMediaServiceRegistry.shared.register(DonbyUHDServiceProvider.shared)
        DonbyDanmakuSourceRegistry.shared.register(DonbyUHDDanmakuBuiltInSourceProvider.shared)
    }

    public static func uninstall() {
        DonbyMediaServiceRegistry.shared.unregister(serverType: .uhdNative)
        DonbyDanmakuSourceRegistry.shared.unregister(providerId: DonbyUHDDanmakuBuiltInSourceProvider.shared.providerId)
    }

    public static var isInstalled: Bool {
        DonbyMediaServiceRegistry.shared.isRegistered(.uhdNative)
    }
}
