import Foundation
import DonbyCore
import DonbyNetwork

public struct UHDLoginResult: Sendable {
    public let token: String
    public let expiresAt: String
}

public struct UHDConnectionTestResult: Sendable {
    public let latencyMs: Int
    public let authenticated: Bool
    public let planName: String?
    public let message: String
}

private struct UHDEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let msg: String?
    let errorCode: String?

    enum CodingKeys: String, CodingKey {
        case ok, data, msg
        case errorCode = "error_code"
    }
}

private struct UHDOkOnly: Decodable {
    let ok: Bool
    let msg: String?
    let errorCode: String?

    enum CodingKeys: String, CodingKey {
        case ok, msg
        case errorCode = "error_code"
    }
}

struct UHDUserStateDTO: Decodable {
    let played: Bool
    let favorite: Bool?
    let positionMs: Int64?
    let progressPct: Int?
    let lastPlayedAt: String?

    enum CodingKeys: String, CodingKey {
        case played
        case favorite
        case positionMs = "position_ms"
        case progressPct = "progress_pct"
        case lastPlayedAt = "last_played_at"
    }
}

struct UHDGenreDTO: Decodable {
    let id: String
    let name: String
    let slug: String?
    let slugs: [String]?

    enum CodingKeys: String, CodingKey {
        case id, name, slug, slugs
    }

    var resolvedSlugs: [String] {
        if let slugs, !slugs.isEmpty { return slugs }
        if let slug, !slug.isEmpty { return [slug] }
        return []
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intId = try? c.decode(Int64.self, forKey: .id) {
            self.id = String(intId)
        } else if let strId = try? c.decode(String.self, forKey: .id) {
            self.id = strId
        } else {
            self.id = ""
        }
        self.name = (try? c.decode(String.self, forKey: .name)) ?? ""
        self.slug = try? c.decodeIfPresent(String.self, forKey: .slug)
        self.slugs = try? c.decodeIfPresent([String].self, forKey: .slugs)
    }
}

struct UHDMediaSummaryDTO: Decodable {
    let id: String
    let tmdbId: Int?
    let type: String
    let title: String
    let originTitle: String?
    let releaseDate: String?
    let releaseYear: Int?
    let rating: Double?
    let posterURL: String?
    let fanartURL: String?
    let logoURL: String?
    let duration: Int64?
    let totalSeasons: Int?
    let versionCount: Int?
    let assetUpdatedAt: String?
    let genres: [UHDGenreDTO]?
    let userState: UHDUserStateDTO?

    enum CodingKeys: String, CodingKey {
        case id
        case tmdbId = "tmdb_id"
        case type
        case title
        case originTitle = "origin_title"
        case releaseDate = "release_date"
        case releaseYear = "release_year"
        case rating
        case posterURL = "poster_url"
        case fanartURL = "fanart_url"
        case logoURL = "logo_url"
        case duration
        case totalSeasons = "total_seasons"
        case versionCount = "version_count"
        case assetUpdatedAt = "asset_updated_at"
        case genres
        case userState = "user_state"
    }
}

struct UHDItemsOnlyDTO<T: Decodable>: Decodable {
    let items: [T]
}

/// Ephemeral in-memory cache for resolved delivery origins (never persisted across sessions).
/// Per UHDNow Streaming API spec, `/resolve` returns `Cache-Control: no-store`; playback,
/// download, and speed-test rounds must always resolve fresh (`cacheTTL: 0`).
actor UHDResolvedDomainCache {
    static let shared = UHDResolvedDomainCache()
    private var entries: [String: (url: URL, expiresAt: Date)] = [:]

    func get(serverId: UUID, domainId: String) -> URL? {
        let key = "\(serverId.uuidString)|\(domainId)"
        if let hit = entries[key], hit.expiresAt > Date() {
            return hit.url
        }
        entries.removeValue(forKey: key)
        return nil
    }

    func set(_ url: URL, serverId: UUID, domainId: String, ttlSeconds: TimeInterval = 0) {
        guard ttlSeconds > 0 else { return }
        let key = "\(serverId.uuidString)|\(domainId)"
        entries[key] = (url: url, expiresAt: Date().addingTimeInterval(ttlSeconds))
    }

    func invalidate(serverId: UUID) {
        let prefix = "\(serverId.uuidString)|"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        NetworkRouteWarmStore.shared.invalidateServer(serverId)
    }
}

actor UHDAssetResponseCache {
    static let shared = UHDAssetResponseCache()
    private var entries: [String: (dto: UHDAssetResponseDTO, expiresAt: Date)] = [:]

    func get(serverId: UUID, itemType: String, itemId: String) -> UHDAssetResponseDTO? {
        let key = "\(serverId.uuidString)|\(itemType)|\(itemId)"
        if let hit = entries[key], hit.expiresAt > Date() {
            return hit.dto
        }
        entries.removeValue(forKey: key)
        return nil
    }

    func set(_ dto: UHDAssetResponseDTO, serverId: UUID, itemType: String, itemId: String, ttlSeconds: TimeInterval = 300) {
        if entries.count > 128 {
            let now = Date()
            entries = entries.filter { $0.value.expiresAt > now }
        }
        let key = "\(serverId.uuidString)|\(itemType)|\(itemId)"
        entries[key] = (dto: dto, expiresAt: Date().addingTimeInterval(ttlSeconds))
    }

    func invalidate(serverId: UUID) {
        let prefix = "\(serverId.uuidString)|"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
    }
}

/// In-memory single-flight for `/resolve` (keyed `serverId|domainId`) and `/assets` (keyed
/// `serverId|itemType|itemId`). Entries live only while the request is in flight and are cleared on
/// completion; nothing is persisted, so `MEDIA_BASE` stays `no-store`.
actor UHDControlPlaneFlights {
    static let shared = UHDControlPlaneFlights()
    private var resolveFlights: [String: Task<URL, Error>] = [:]
    private var assetFlights: [String: Task<UHDAssetResponseDTO, Error>] = [:]

    func resolve(key: String, _ operation: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let existing = resolveFlights[key] {
            return try await existing.value
        }
        let task = Task<URL, Error> { try await operation() }
        resolveFlights[key] = task
        defer { resolveFlights[key] = nil }
        return try await task.value
    }

    func assets(
        key: String,
        _ operation: @escaping @Sendable () async throws -> UHDAssetResponseDTO
    ) async throws -> UHDAssetResponseDTO {
        if let existing = assetFlights[key] {
            return try await existing.value
        }
        let task = Task<UHDAssetResponseDTO, Error> { try await operation() }
        assetFlights[key] = task
        defer { assetFlights[key] = nil }
        return try await task.value
    }
}

// MARK: - UHDStreamClient

public final class UHDStreamClient: Sendable {
    public static let shared = UHDStreamClient()

    let apiSession: URLSession

    private init() {
        self.apiSession = DonbyNetworkSession.sharedURLSession
    }

    public var appVersion: String {
        DonbyAppInfo.version
    }

    func normalizedAPIBase(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    /// Returns the active `API_BASE` (selected line's domain, or initial `UHD_BASE` if no line is selected).
    func apiBase(for server: EmbyServerConfig) -> String {
        let active = normalizedAPIBase(server.activeBaseURL)
        if !active.isEmpty { return active }
        return normalizedAPIBase(server.mainLineURL)
    }

    func makeRequest(
        baseURL: String,
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        token: String = "",
        bodyData: Data? = nil,
        timeout: TimeInterval = 15,
        extraHeaders: [String: String] = [:]
    ) throws -> URLRequest {
        let cleanBase = normalizedAPIBase(baseURL)
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard var components = URLComponents(string: cleanBase + cleanPath) else {
            throw EmbyClientError.invalidServerURL(cleanBase + cleanPath)
        }
        if !queryItems.isEmpty {
            components.queryItems = (components.queryItems ?? []) + queryItems
        }
        guard let url = components.url else {
            throw EmbyClientError.invalidServerURL(cleanBase + cleanPath)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Donby/\(appVersion) (macOS)", forHTTPHeaderField: "User-Agent")
        if !token.isEmpty {
            // UHD Native streaming API requires raw token without Bearer prefix
            req.setValue(token, forHTTPHeaderField: "Authorization")
        }
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private func retryAfterSeconds(from http: HTTPURLResponse) -> Int? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let secs = Int(raw), secs > 0 else {
            return nil
        }
        return secs
    }

    private func friendlyHTTPError(
        statusCode: Int,
        serverMsg: String,
        retryAfterSeconds: Int? = nil,
        context: String? = nil
    ) -> EmbyClientError {
        let cleanMsg = serverMsg.trimmingCharacters(in: .whitespacesAndNewlines)
        if statusCode == 401 {
            if !cleanMsg.isEmpty {
                return .httpStatus(401, cleanMsg)
            }
            return .unauthorized
        }
        if statusCode == 429 {
            if !cleanMsg.isEmpty {
                if let retryAfterSeconds, !cleanMsg.contains("秒") {
                    return .httpStatus(429, L10n.f("uhd.error.rateLimitedSuffix", "%1$@（请 %2$@ 秒后重试）", String(describing: cleanMsg), String(describing: retryAfterSeconds)))
                }
                return .httpStatus(429, cleanMsg)
            }
            if let retryAfterSeconds {
                return .httpStatus(429, L10n.f("uhd.error.rateLimitedRetry", "请求过于频繁，请 %@ 秒后重试", String(describing: retryAfterSeconds)))
            }
            return .httpStatus(429, L10n.t("uhd.error.rateLimited", "请求过于频繁，请稍后重试"))
        }
        if !cleanMsg.isEmpty {
            return .httpStatus(statusCode, cleanMsg)
        }
        switch statusCode {
        case 400: return .httpStatus(400, context ?? L10n.t("uhd.error.badRequest", "请求参数无效"))
        case 403: return .httpStatus(403, context ?? L10n.t("uhd.error.forbidden", "订阅无效或权限不足"))
        case 404: return .httpStatus(404, context ?? L10n.t("uhd.error.notFound", "资源不存在或线路已失效"))
        case 409: return .httpStatus(409, context ?? L10n.t("uhd.error.conflict", "设备会话已达上限或状态冲突"))
        case 503: return .httpStatus(503, L10n.t("uhd.error.unavailable", "服务暂不可用，请稍后重试"))
        default: return .httpStatus(statusCode, context ?? L10n.t("uhd.error.server", "服务端异常"))
        }
    }

    func performRequest<T: Decodable>(
        _ type: T.Type,
        request: URLRequest,
        priority: APIRequestGate.Priority = .normal,
        errorContext: String? = nil
    ) async throws -> T {
        try await APIRequestGate.shared.withPermit(priority: priority) {
            let (data, response) = try await self.apiSession.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let errDTO = try? JSONDecoder().decode(UHDOkOnly.self, from: data)
                let errMsg = errDTO?.msg ?? ""
                if let code = errDTO?.errorCode, !code.isEmpty {
                    DonbyLogger.shared.log(
                        "UHD API HTTP \(http.statusCode) [\(code)] \(request.url?.path ?? "")",
                        level: .warning,
                        subsystem: "UHD"
                    )
                }
                throw self.friendlyHTTPError(
                    statusCode: http.statusCode,
                    serverMsg: errMsg,
                    retryAfterSeconds: self.retryAfterSeconds(from: http),
                    context: errorContext
                )
            }
            let envelope = try JSONDecoder().decode(UHDEnvelope<T>.self, from: data)
            guard envelope.ok, let payload = envelope.data else {
                throw EmbyClientError.httpStatus(500, envelope.msg ?? L10n.t("uhd.error.apiAbnormal", "UHD 接口返回异常"))
            }
            return payload
        }
    }

    func performAction(
        request: URLRequest,
        priority: APIRequestGate.Priority = .normal,
        errorContext: String? = nil
    ) async throws {
        try await APIRequestGate.shared.withPermit(priority: priority) {
            let (data, response) = try await self.apiSession.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let errDTO = try? JSONDecoder().decode(UHDOkOnly.self, from: data)
                let errMsg = errDTO?.msg ?? ""
                if let code = errDTO?.errorCode, !code.isEmpty {
                    DonbyLogger.shared.log(
                        "UHD API HTTP \(http.statusCode) [\(code)] \(request.url?.path ?? "")",
                        level: .warning,
                        subsystem: "UHD"
                    )
                }
                throw self.friendlyHTTPError(
                    statusCode: http.statusCode,
                    serverMsg: errMsg,
                    retryAfterSeconds: self.retryAfterSeconds(from: http),
                    context: errorContext
                )
            }
            if !data.isEmpty, let okOnly = try? JSONDecoder().decode(UHDOkOnly.self, from: data), !okOnly.ok {
                throw EmbyClientError.httpStatus(500, okOnly.msg ?? errorContext ?? L10n.t("uhd.error.apiAbnormal", "UHD 接口返回异常"))
            }
        }
    }
}

// MARK: - Single-Flight Control-Plane Fetches

extension UHDStreamClient {
    /// Single-flight `/assets` fetch: shelf warm, detail prefetch and click-time resolve share one GET.
    func fetchAssetsSingleFlight(
        server: EmbyServerConfig,
        itemKind: String,
        itemId: String,
        request: URLRequest,
        playbackPriority: Bool
    ) async throws -> UHDAssetResponseDTO {
        let key = "\(server.id.uuidString)|\(itemKind)|\(itemId)"
        let serverId = server.id
        return try await UHDControlPlaneFlights.shared.assets(key: key) { [self] in
            let dto = try await self.performRequest(
                UHDAssetResponseDTO.self,
                request: request,
                priority: playbackPriority ? .playback : .normal
            )
            await UHDAssetResponseCache.shared.set(dto, serverId: serverId, itemType: itemKind, itemId: itemId)
            return dto
        }
    }
}
