import Foundation
import DonbyCore

// MARK: - DandanPlay v2 Wire DTOs

private struct DanmakuMatchResponseDTO: Decodable {
    let matches: [DanmakuMatchEntryDTO]?
}

private struct DanmakuMatchEntryDTO: Decodable {
    let episodeId: Int?
    let animeId: Int?
    let animeTitle: String?
    let episodeTitle: String?
    let typeDescription: String?
}

private struct DanmakuSearchAnimeResponseDTO: Decodable {
    let animes: [DanmakuAnimeSummaryDTO]?
}

private struct DanmakuAnimeSummaryDTO: Decodable {
    let animeId: Int?
    let animeTitle: String?
    let typeDescription: String?
    /// Optional upstream source key; decodes to nil when the server omits it.
    let source: String?
}

private struct DanmakuBangumiResponseDTO: Decodable {
    let bangumi: DanmakuBangumiDetailDTO?
}

private struct DanmakuBangumiDetailDTO: Decodable {
    let animeId: Int?
    let animeTitle: String?
    let episodes: [DanmakuEpisodeDTO]?
}

private struct DanmakuEpisodeDTO: Decodable {
    let episodeId: Int?
    let episodeTitle: String?
    /// Upstream sends a string ("1"..."n"); a numeric value is accepted too.
    let episodeNumber: Int?

    private enum CodingKeys: String, CodingKey { case episodeId, episodeTitle, episodeNumber }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodeId = try c.decodeIfPresent(Int.self, forKey: .episodeId)
        episodeTitle = try c.decodeIfPresent(String.self, forKey: .episodeTitle)
        if let number = try? c.decodeIfPresent(Int.self, forKey: .episodeNumber) {
            episodeNumber = number
        } else if let text = try? c.decodeIfPresent(String.self, forKey: .episodeNumber) {
            episodeNumber = Int(text.trimmingCharacters(in: .whitespaces))
        } else {
            episodeNumber = nil
        }
    }
}

private struct DanmakuCommentsResponseDTO: Decodable {
    let comments: [DanmakuRawCommentDTO]?
}

private struct DanmakuRawCommentDTO: Decodable {
    let cid: Int64?
    let p: String?
    let m: String?
}

// MARK: - Client Public Result Types

public struct DanmakuAutoLoadResult: Sendable {
    public let source: DanmakuSourceConfig
    public let matchedTitle: String
    public let episodeId: Int
    public let comments: [DanmakuComment]
    /// Episode-level platform when known (episode tag first, then anime title / source).
    public let platform: DanmakuPlatform?

    public init(
        source: DanmakuSourceConfig,
        matchedTitle: String,
        episodeId: Int,
        comments: [DanmakuComment],
        platform: DanmakuPlatform? = nil
    ) {
        self.source = source
        self.matchedTitle = matchedTitle
        self.episodeId = episodeId
        self.comments = comments
        self.platform = platform
    }
}

public struct DanmakuConnectionTestResult: Sendable {
    public let ok: Bool
    public let latencyMs: Int
    public let matchCount: Int
    public let message: String

    public init(ok: Bool, latencyMs: Int, matchCount: Int, message: String) {
        self.ok = ok
        self.latencyMs = latencyMs
        self.matchCount = matchCount
        self.message = message
    }
}

// MARK: - Session Cache & Manual Match Memory

actor DanmakuSessionCache {
    static let shared = DanmakuSessionCache()

    struct CachedBangumi {
        let animeTitle: String
        let platform: DanmakuPlatform?
        let episodes: [DanmakuBangumiEpisode]
        let priorityFingerprint: String
    }

    struct ManualSeriesBinding {
        let sourceId: String
        let animeTitle: String
        let episodes: [DanmakuEpisodeOption]
    }

    static let maxBangumiEntries = 64
    static let maxCommentEntries = 12
    static let maxManualBindingEntries = 64

    private var bangumiByKey: [String: CachedBangumi] = [:]
    private var recentBangumiKeys: [String] = []
    private var commentsByKey: [String: [DanmakuComment]] = [:]
    private var recentCommentKeys: [String] = []
    private var manualSeriesBindings: [String: ManualSeriesBinding] = [:]
    private var recentManualBindingKeys: [String] = []

    private func commentKey(sourceId: String, episodeId: Int) -> String {
        "\(sourceId)|\(episodeId)"
    }

    private static func recordAccess(
        key: String,
        order: inout [String],
        maxEntries: Int,
        evict: (String) -> Void
    ) {
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            evict(oldest)
        }
    }

    /// A hit is only returned when it was chosen under the same priority settings.
    func cachedBangumi(sourceId: String, keyword: String, season: Int?, priorityFingerprint: String) -> CachedBangumi? {
        let key = DanmakuClient.bangumiCacheKey(sourceId: sourceId, keyword: keyword, season: season)
        guard let hit = bangumiByKey[key], hit.priorityFingerprint == priorityFingerprint else { return nil }
        recentBangumiKeys.removeAll { $0 == key }
        recentBangumiKeys.append(key)
        return hit
    }

    func storeBangumi(sourceId: String, keyword: String, season: Int?, value: CachedBangumi) {
        guard !value.episodes.isEmpty else { return }
        let key = DanmakuClient.bangumiCacheKey(sourceId: sourceId, keyword: keyword, season: season)
        bangumiByKey[key] = value
        Self.recordAccess(key: key, order: &recentBangumiKeys, maxEntries: Self.maxBangumiEntries) { oldest in
            bangumiByKey.removeValue(forKey: oldest)
        }
    }

    func cachedComments(sourceId: String, episodeId: Int) -> [DanmakuComment]? {
        let key = commentKey(sourceId: sourceId, episodeId: episodeId)
        guard let hit = commentsByKey[key] else { return nil }
        recentCommentKeys.removeAll { $0 == key }
        recentCommentKeys.append(key)
        return hit
    }

    func storeComments(_ comments: [DanmakuComment], sourceId: String, episodeId: Int) {
        let key = commentKey(sourceId: sourceId, episodeId: episodeId)
        commentsByKey[key] = comments
        Self.recordAccess(key: key, order: &recentCommentKeys, maxEntries: Self.maxCommentEntries) { oldest in
            commentsByKey.removeValue(forKey: oldest)
        }
    }

    func storeManualBinding(seriesKey: String, sourceId: String, animeTitle: String, episodes: [DanmakuEpisodeOption]) {
        guard !seriesKey.isEmpty, !episodes.isEmpty else { return }
        manualSeriesBindings[seriesKey] = ManualSeriesBinding(
            sourceId: sourceId,
            animeTitle: animeTitle,
            episodes: episodes
        )
        Self.recordAccess(key: seriesKey, order: &recentManualBindingKeys, maxEntries: Self.maxManualBindingEntries) { oldest in
            manualSeriesBindings.removeValue(forKey: oldest)
        }
    }

    func manualBinding(for seriesKey: String) -> ManualSeriesBinding? {
        guard !seriesKey.isEmpty, let hit = manualSeriesBindings[seriesKey] else { return nil }
        recentManualBindingKeys.removeAll { $0 == seriesKey }
        recentManualBindingKeys.append(seriesKey)
        return hit
    }

    func clearAll() {
        bangumiByKey.removeAll()
        recentBangumiKeys.removeAll()
        commentsByKey.removeAll()
        recentCommentKeys.removeAll()
        manualSeriesBindings.removeAll()
        recentManualBindingKeys.removeAll()
    }
}

// MARK: - Unified DandanPlay v2 Danmaku Client

/// Universal DandanPlay v2 compatible danmaku API client for all servers (Emby, Jellyfin, UHDNow, local media).
/// Auto-load orchestration lives in DanmakuAutoLoader.swift.
public final class DanmakuClient: Sendable {
    public static let shared = DanmakuClient()
    private let session: URLSession

    private init() {
        self.session = DonbyNetworkSession.sharedURLSession
    }

    /// Bangumi cache key `sourceId|keyword|S<n>`; `S-` when the item has no season, so movies never
    /// share an entry with real Season 0 specials. The keyword is lowercased exactly as before.
    static func bangumiCacheKey(sourceId: String, keyword: String, season: Int?) -> String {
        "\(sourceId)|\(keyword.lowercased())|S\(season.map(String.init) ?? "-")"
    }

    /// Empty comment results are never cached, so a later retry can still find comments.
    static func shouldCacheComments(_ comments: [DanmakuComment]) -> Bool {
        !comments.isEmpty
    }

    private func makeRequest(
        source: DanmakuSourceConfig,
        v2Path: String,
        queryItems: [URLQueryItem] = [],
        method: String = "GET",
        timeout: TimeInterval = 12
    ) throws -> URLRequest {
        guard let url = DanmakuEndpointNormalizer.endpointURL(
            baseURL: source.baseURL,
            v2Path: v2Path,
            queryItems: queryItems
        ) else {
            throw EmbyClientError.invalidServerURL(PlaybackDiagnosticsRedactor.redact(source.baseURL))
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Donby/\(DonbyAppInfo.version) (macOS)", forHTTPHeaderField: "User-Agent")

        let trimmedToken = source.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            let trimmedHeader = source.authHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
            let headerName = trimmedHeader.isEmpty ? "Authorization" : trimmedHeader
            req.setValue(trimmedToken, forHTTPHeaderField: headerName)
        }
        return req
    }

    private func performData(request: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: request)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if http.statusCode == 429 {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After") ?? "6"
                throw EmbyClientError.httpStatus(429, L10n.f("danmaku.error.rateLimited", "弹幕请求过于频繁，请 %@ 秒后重试", String(describing: retryAfter)))
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw EmbyClientError.httpStatus(http.statusCode, L10n.f("danmaku.error.authFailed", "弹幕接口鉴权失败（HTTP %@），请检查地址中的 Token 或鉴权头", String(describing: http.statusCode)))
            }
            if http.statusCode == 404 {
                throw EmbyClientError.httpStatus(404, L10n.t("danmaku.error.pathNotFound", "弹幕接口路径不存在（HTTP 404），请检查 API 地址是否为标准弹弹play v2 接口"))
            }
            throw EmbyClientError.httpStatus(http.statusCode, L10n.f("danmaku.error.httpStatus", "弹幕服务返回 HTTP %@", String(describing: http.statusCode)))
        }
        return data
    }

    public func match(
        source: DanmakuSourceConfig,
        fileName: String,
        fileSize: Int64 = 0,
        videoDurationSeconds: Int = 0
    ) async throws -> [DanmakuAnimeMatch] {
        var req = try makeRequest(source: source, v2Path: "match", method: "POST", timeout: 12)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "fileName": fileName,
            "fileHash": "00000000000000000000000000000000",
            "fileSize": max(0, fileSize),
            "videoDuration": max(0, videoDurationSeconds),
            "matchMode": "fileNameOnly"
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let data = try await performData(request: req)
        let dto = try JSONDecoder().decode(DanmakuMatchResponseDTO.self, from: data)
        return (dto.matches ?? []).compactMap { m in
            guard let aid = m.animeId, let title = m.animeTitle, !title.isEmpty else { return nil }
            return DanmakuAnimeMatch(
                animeId: aid,
                animeTitle: title,
                episodeId: m.episodeId,
                episodeTitle: m.episodeTitle,
                typeDescription: m.typeDescription,
                platform: DanmakuSourceTagExtractor.extract(title).platform
            )
        }
    }

    public func searchAnime(
        source: DanmakuSourceConfig,
        keyword: String
    ) async throws -> [DanmakuAnimeMatch] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let req = try makeRequest(
            source: source,
            v2Path: "search/anime",
            queryItems: [URLQueryItem(name: "keyword", value: trimmed)],
            timeout: 12
        )
        let data = try await performData(request: req)
        let dto = try JSONDecoder().decode(DanmakuSearchAnimeResponseDTO.self, from: data)
        return (dto.animes ?? []).compactMap { a in
            guard let aid = a.animeId, let title = a.animeTitle, !title.isEmpty else { return nil }
            return DanmakuAnimeMatch(
                animeId: aid,
                animeTitle: title,
                typeDescription: a.typeDescription,
                platform: DanmakuSourceTagExtractor.extract(title, explicitSource: a.source).platform
            )
        }
    }

    public func fetchBangumiEpisodes(
        source: DanmakuSourceConfig,
        animeId: Int
    ) async throws -> [DanmakuEpisodeOption] {
        try await fetchBangumiDetailed(source: source, animeId: animeId).map(\.option)
    }

    /// Bangumi episodes with their server episode number. Each episode's platform comes from its own
    /// title tag first, then the bangumi anime title, then `fallbackPlatform`.
    func fetchBangumiDetailed(
        source: DanmakuSourceConfig,
        animeId: Int,
        fallbackPlatform: DanmakuPlatform? = nil
    ) async throws -> [DanmakuBangumiEpisode] {
        let req = try makeRequest(source: source, v2Path: "bangumi/\(animeId)", timeout: 12)
        let data = try await performData(request: req)
        let dto = try JSONDecoder().decode(DanmakuBangumiResponseDTO.self, from: data)
        let animeTitle = dto.bangumi?.animeTitle
        return (dto.bangumi?.episodes ?? []).compactMap { ep in
            guard let eid = ep.episodeId else { return nil }
            let platform = DanmakuSourceTagExtractor.resolvePlatform(
                episodeTitle: ep.episodeTitle,
                animeTitle: animeTitle,
                explicitSource: nil
            ) ?? fallbackPlatform
            let option = DanmakuEpisodeOption(
                episodeId: eid,
                episodeTitle: ep.episodeTitle ?? L10n.f("media.episode.numbered", "第 %@ 集", String(describing: eid)),
                platform: platform
            )
            return DanmakuBangumiEpisode(option: option, number: ep.episodeNumber)
        }
    }

    public func fetchComments(
        source: DanmakuSourceConfig,
        commentId: Int
    ) async throws -> [DanmakuComment] {
        if let cached = await DanmakuSessionCache.shared.cachedComments(sourceId: source.id, episodeId: commentId) {
            return cached
        }
        let req = try makeRequest(
            source: source,
            v2Path: "comment/\(commentId)",
            queryItems: [
                URLQueryItem(name: "withRelated", value: "true"),
                URLQueryItem(name: "chConvert", value: "1")
            ],
            timeout: 16
        )
        let data = try await performData(request: req)
        let parsed = try await Task.detached(priority: .utility) {
            let dto = try JSONDecoder().decode(DanmakuCommentsResponseDTO.self, from: data)
            return Self.parseComments(dto.comments ?? [])
        }.value
        if Self.shouldCacheComments(parsed) {
            await DanmakuSessionCache.shared.storeComments(parsed, sourceId: source.id, episodeId: commentId)
        }
        return parsed
    }

    public func testConnection(source: DanmakuSourceConfig) async -> DanmakuConnectionTestResult {
        guard source.normalizedBaseURL != nil else {
            return DanmakuConnectionTestResult(ok: false, latencyMs: 0, matchCount: 0, message: L10n.t("danmaku.test.invalidURL", "请输入有效的 http(s) 弹幕 API 地址"))
        }
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let found = try await searchAnime(source: source, keyword: "你的名字")
            let ms = max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return DanmakuConnectionTestResult(
                ok: true,
                latencyMs: ms,
                matchCount: found.count,
                message: L10n.f("danmaku.test.success", "连接成功（%1$@ ms，返回 %2$@ 条剧目）", String(describing: ms), String(describing: found.count))
            )
        } catch {
            let ms = max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return DanmakuConnectionTestResult(
                ok: false,
                latencyMs: ms,
                matchCount: 0,
                message: error.localizedDescription
            )
        }
    }

    public func rememberManualSeriesMatch(
        seriesKey: String,
        sourceId: String,
        animeTitle: String,
        episodes: [DanmakuEpisodeOption]
    ) async {
        await DanmakuSessionCache.shared.storeManualBinding(
            seriesKey: seriesKey,
            sourceId: sourceId,
            animeTitle: animeTitle,
            episodes: episodes
        )
    }

    public func clearSessionCache() async {
        await DanmakuSessionCache.shared.clearAll()
    }

    public static func seriesBindingKey(for item: EmbyItem) -> String {
        if let sid = item.seriesId, !sid.isEmpty {
            let season = item.parentIndexNumber.map { "S\($0)" } ?? ""
            return "\(item.serverId ?? "")|\(sid)|\(season)"
        }
        if item.isEpisode, let sName = item.seriesName, !sName.isEmpty {
            let season = item.parentIndexNumber.map { "S\($0)" } ?? ""
            return "\(item.serverId ?? "")|\(sName.lowercased())|\(season)"
        }
        return ""
    }

    private static func parseComments(_ raw: [DanmakuRawCommentDTO]) -> [DanmakuComment] {
        var parsed: [DanmakuComment] = []
        parsed.reserveCapacity(min(raw.count, 12_000))
        for (idx, item) in raw.enumerated() {
            if let comment = DanmakuCommentParser.parseDandanPlayComment(
                cid: item.cid,
                p: item.p,
                m: item.m,
                fallbackIndex: idx
            ) {
                parsed.append(comment)
            }
        }
        parsed.sort { $0.timeSeconds < $1.timeSeconds }
        return parsed
    }
}
