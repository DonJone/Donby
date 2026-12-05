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

    public init(
        source: DanmakuSourceConfig,
        matchedTitle: String,
        episodeId: Int,
        comments: [DanmakuComment]
    ) {
        self.source = source
        self.matchedTitle = matchedTitle
        self.episodeId = episodeId
        self.comments = comments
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

private actor DanmakuSessionCache {
    static let shared = DanmakuSessionCache()

    struct CachedBangumi {
        let animeTitle: String
        let episodes: [DanmakuEpisodeOption]
    }

    struct ManualSeriesBinding {
        let sourceId: String
        let animeTitle: String
        let episodes: [DanmakuEpisodeOption]
    }

    private var bangumiByKey: [String: CachedBangumi] = [:]
    private var commentsByKey: [String: [DanmakuComment]] = [:]
    private var recentCommentKeys: [String] = []
    private var manualSeriesBindings: [String: ManualSeriesBinding] = [:]

    private func bangumiKey(sourceId: String, keyword: String) -> String {
        "\(sourceId)|\(keyword.lowercased())"
    }

    private func commentKey(sourceId: String, episodeId: Int) -> String {
        "\(sourceId)|\(episodeId)"
    }

    func cachedBangumi(sourceId: String, keyword: String) -> CachedBangumi? {
        bangumiByKey[bangumiKey(sourceId: sourceId, keyword: keyword)]
    }

    func storeBangumi(sourceId: String, keyword: String, animeTitle: String, episodes: [DanmakuEpisodeOption]) {
        bangumiByKey[bangumiKey(sourceId: sourceId, keyword: keyword)] = CachedBangumi(
            animeTitle: animeTitle,
            episodes: episodes
        )
    }

    func cachedComments(sourceId: String, episodeId: Int) -> [DanmakuComment]? {
        commentsByKey[commentKey(sourceId: sourceId, episodeId: episodeId)]
    }

    func storeComments(_ comments: [DanmakuComment], sourceId: String, episodeId: Int) {
        let key = commentKey(sourceId: sourceId, episodeId: episodeId)
        commentsByKey[key] = comments
        recentCommentKeys.removeAll { $0 == key }
        recentCommentKeys.append(key)
        if recentCommentKeys.count > 12, let oldest = recentCommentKeys.first {
            recentCommentKeys.removeFirst()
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
    }

    func manualBinding(for seriesKey: String) -> ManualSeriesBinding? {
        guard !seriesKey.isEmpty else { return nil }
        return manualSeriesBindings[seriesKey]
    }

    func clearAll() {
        bangumiByKey.removeAll()
        commentsByKey.removeAll()
        recentCommentKeys.removeAll()
        manualSeriesBindings.removeAll()
    }
}

// MARK: - Unified DandanPlay v2 Danmaku Client

/// Universal DandanPlay v2 compatible danmaku API client for all servers (Emby, Jellyfin, UHDNow, local media).
public final class DanmakuClient: Sendable {
    public static let shared = DanmakuClient()
    private let session: URLSession

    private init() {
        self.session = DonbyNetworkSession.sharedURLSession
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
                throw EmbyClientError.httpStatus(429, "弹幕请求过于频繁，请 \(retryAfter) 秒后重试")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw EmbyClientError.httpStatus(http.statusCode, "弹幕接口鉴权失败（HTTP \(http.statusCode)），请检查地址中的 Token 或鉴权头")
            }
            if http.statusCode == 404 {
                throw EmbyClientError.httpStatus(404, "弹幕接口路径不存在（HTTP 404），请检查 API 地址是否为标准弹弹play v2 接口")
            }
            throw EmbyClientError.httpStatus(http.statusCode, "弹幕服务返回 HTTP \(http.statusCode)")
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
                typeDescription: m.typeDescription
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
                typeDescription: a.typeDescription
            )
        }
    }

    public func fetchBangumiEpisodes(
        source: DanmakuSourceConfig,
        animeId: Int
    ) async throws -> [DanmakuEpisodeOption] {
        let req = try makeRequest(source: source, v2Path: "bangumi/\(animeId)", timeout: 12)
        let data = try await performData(request: req)
        let dto = try JSONDecoder().decode(DanmakuBangumiResponseDTO.self, from: data)
        return (dto.bangumi?.episodes ?? []).compactMap { ep in
            guard let eid = ep.episodeId else { return nil }
            return DanmakuEpisodeOption(episodeId: eid, episodeTitle: ep.episodeTitle ?? "第 \(eid) 集")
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
        await DanmakuSessionCache.shared.storeComments(parsed, sourceId: source.id, episodeId: commentId)
        return parsed
    }

    public func testConnection(source: DanmakuSourceConfig) async -> DanmakuConnectionTestResult {
        guard source.normalizedBaseURL != nil else {
            return DanmakuConnectionTestResult(ok: false, latencyMs: 0, matchCount: 0, message: "请输入有效的 http(s) 弹幕 API 地址")
        }
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let found = try await searchAnime(source: source, keyword: "你的名字")
            let ms = max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return DanmakuConnectionTestResult(
                ok: true,
                latencyMs: ms,
                matchCount: found.count,
                message: "连接成功（\(ms) ms，返回 \(found.count) 条剧目）"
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

    /// Auto-matches a movie or episode across an ordered list of enabled danmaku sources with automatic fallback.
    public func autoLoadComments(
        sources: [DanmakuSourceConfig],
        item: EmbyItem,
        mediaSource: MediaSourceInfo?
    ) async -> DanmakuAutoLoadResult? {
        let enabledSources = sources.filter { $0.isEnabled && $0.normalizedBaseURL != nil }
        guard !enabledSources.isEmpty else { return nil }

        let seriesKey = Self.seriesBindingKey(for: item)

        // 0. Check manual series binding first so switching episodes preserves the user's chosen anime
        if item.isEpisode,
           !seriesKey.isEmpty,
           let binding = await DanmakuSessionCache.shared.manualBinding(for: seriesKey),
           let source = enabledSources.first(where: { $0.id == binding.sourceId }) {
            let chosen = Self.pickEpisode(from: binding.episodes, for: item)
            if let comments = try? await fetchComments(source: source, commentId: chosen.episodeId), !comments.isEmpty {
                return DanmakuAutoLoadResult(
                    source: source,
                    matchedTitle: "\(binding.animeTitle) · \(chosen.episodeTitle)",
                    episodeId: chosen.episodeId,
                    comments: comments
                )
            }
        }

        for source in enabledSources {
            if Task.isCancelled { return nil }
            if let result = try? await autoLoadFromSingleSource(source: source, item: item, mediaSource: mediaSource),
               !result.comments.isEmpty {
                return result
            }
        }
        return nil
    }

    private func autoLoadFromSingleSource(
        source: DanmakuSourceConfig,
        item: EmbyItem,
        mediaSource: MediaSourceInfo?
    ) async throws -> DanmakuAutoLoadResult? {
        let keyword = (item.isEpisode ? (item.seriesName ?? item.name) : item.name)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Fast path: hit in-memory series bangumi episode map (0ms lookup when switching episodes)
        if !keyword.isEmpty,
           let cached = await DanmakuSessionCache.shared.cachedBangumi(sourceId: source.id, keyword: keyword),
           !cached.episodes.isEmpty {
            let chosen = Self.pickEpisode(from: cached.episodes, for: item)
            let comments = try await fetchComments(source: source, commentId: chosen.episodeId)
            return DanmakuAutoLoadResult(
                source: source,
                matchedTitle: "\(cached.animeTitle) · \(chosen.episodeTitle)",
                episodeId: chosen.episodeId,
                comments: comments
            )
        }

        // 2. For series episodes with a clean series title & episode index, go straight to keyword search + bangumi
        if item.isEpisode, !keyword.isEmpty {
            if let searchResults = try? await searchAnime(source: source, keyword: keyword),
               let firstAnime = Self.pickBestAnime(from: searchResults, for: item),
               let episodes = try? await fetchBangumiEpisodes(source: source, animeId: firstAnime.animeId),
               !episodes.isEmpty {
                await DanmakuSessionCache.shared.storeBangumi(
                    sourceId: source.id,
                    keyword: keyword,
                    animeTitle: firstAnime.animeTitle,
                    episodes: episodes
                )
                let chosen = Self.pickEpisode(from: episodes, for: item)
                let comments = try await fetchComments(source: source, commentId: chosen.episodeId)
                return DanmakuAutoLoadResult(
                    source: source,
                    matchedTitle: "\(firstAnime.animeTitle) · \(chosen.episodeTitle)",
                    episodeId: chosen.episodeId,
                    comments: comments
                )
            }
        }

        // 3. Fallback: fileName match -> keyword search
        let queryName: String = {
            if item.isEpisode, let series = item.seriesName, !series.isEmpty {
                let epStr = item.episodeCodeString ?? (item.indexNumber.map { "E\($0)" } ?? "")
                return "\(series) \(epStr)".trimmingCharacters(in: .whitespaces)
            }
            if let srcName = mediaSource?.name, !srcName.isEmpty, srcName.count >= 4 {
                return "\(item.name) \(srcName)"
            }
            return item.name
        }()

        let matches = (try? await match(
            source: source,
            fileName: queryName,
            fileSize: mediaSource?.size ?? 0,
            videoDurationSeconds: Int(item.durationSeconds)
        )) ?? []

        if let best = matches.first, let epId = best.episodeId {
            let comments = try await fetchComments(source: source, commentId: epId)
            let label = [best.animeTitle, best.episodeTitle]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return DanmakuAutoLoadResult(
                source: source,
                matchedTitle: label.isEmpty ? item.name : label,
                episodeId: epId,
                comments: comments
            )
        }

        guard !keyword.isEmpty else { return nil }
        let searchResults = try await searchAnime(source: source, keyword: keyword)
        guard let firstAnime = Self.pickBestAnime(from: searchResults, for: item) else { return nil }
        let episodes = try await fetchBangumiEpisodes(source: source, animeId: firstAnime.animeId)
        guard !episodes.isEmpty else { return nil }
        await DanmakuSessionCache.shared.storeBangumi(
            sourceId: source.id,
            keyword: keyword,
            animeTitle: firstAnime.animeTitle,
            episodes: episodes
        )
        let chosen = Self.pickEpisode(from: episodes, for: item)
        let comments = try await fetchComments(source: source, commentId: chosen.episodeId)
        return DanmakuAutoLoadResult(
            source: source,
            matchedTitle: "\(firstAnime.animeTitle) · \(chosen.episodeTitle)",
            episodeId: chosen.episodeId,
            comments: comments
        )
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

    private static func pickBestAnime(from results: [DanmakuAnimeMatch], for item: EmbyItem) -> DanmakuAnimeMatch? {
        guard !results.isEmpty else { return nil }
        if item.isEpisode, let season = item.parentIndexNumber, season > 1 {
            let seasonHints = ["第\(season)季", "第 \(season) 季", "Season \(season)", "S\(season)", " \(season)"]
            if let seasonMatch = results.first(where: { match in
                seasonHints.contains(where: { match.animeTitle.localizedCaseInsensitiveContains($0) })
            }) {
                return seasonMatch
            }
        }
        return results.first
    }

    private static func pickEpisode(from episodes: [DanmakuEpisodeOption], for item: EmbyItem) -> DanmakuEpisodeOption {
        if item.isEpisode, let epNum = item.indexNumber, epNum >= 1 {
            if epNum <= episodes.count {
                return episodes[epNum - 1]
            }
        }
        return episodes[0]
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
