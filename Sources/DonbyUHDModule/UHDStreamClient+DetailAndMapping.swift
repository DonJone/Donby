import Foundation
import DonbyCore
import DonbyNetwork

struct UHDMediaDetailDTO: Decodable {
    let id: String
    let type: String
    let title: String
    let originTitle: String?
    let tagline: String?
    let description: String?
    let releaseDate: String?
    let releaseYear: Int?
    let rating: Double?
    let posterURL: String?
    let fanartURL: String?
    let logoURL: String?
    let duration: Int64?
    let totalSeasons: Int?
    let versionCount: Int?
    let genres: [UHDGenreDTO]?
    let userState: UHDUserStateDTO?
    let status: String?
    let tmdbId: Int?
    let imdbId: String?
    let doubanId: String?
    let assetUpdatedAt: String?
    let lastAirDate: String?

    enum CodingKeys: String, CodingKey {
        case id, type, title, tagline, description, rating, duration, genres, status
        case originTitle = "origin_title"
        case releaseDate = "release_date"
        case releaseYear = "release_year"
        case posterURL = "poster_url"
        case fanartURL = "fanart_url"
        case logoURL = "logo_url"
        case totalSeasons = "total_seasons"
        case versionCount = "version_count"
        case userState = "user_state"
        case tmdbId = "tmdb_id"
        case imdbId = "imdb_id"
        case doubanId = "douban_id"
        case assetUpdatedAt = "asset_updated_at"
        case lastAirDate = "last_air_date"
    }
}

private struct UHDSeasonCardDTO: Decodable {
    let id: String
    let mediaId: String
    let seasonNumber: Int
    let title: String?
    let description: String?
    let posterURL: String?
    let totalEpisodes: Int
    let userState: UHDUserStateDTO

    enum CodingKeys: String, CodingKey {
        case id
        case mediaId = "media_id"
        case seasonNumber = "season_number"
        case title, description
        case posterURL = "poster_url"
        case totalEpisodes = "total_episodes"
        case userState = "user_state"
    }
}

struct UHDEpisodeCardDTO: Decodable {
    let id: String
    let mediaId: String
    let seasonId: String
    let episodeNumber: Int
    let title: String?
    let description: String?
    let airDate: String?
    let thumbURL: String?
    let duration: Int64
    let versionCount: Int
    let userState: UHDUserStateDTO

    enum CodingKeys: String, CodingKey {
        case id
        case mediaId = "media_id"
        case seasonId = "season_id"
        case episodeNumber = "episode_number"
        case title, description
        case airDate = "air_date"
        case thumbURL = "thumb_url"
        case duration
        case versionCount = "version_count"
        case userState = "user_state"
    }
}

private struct UHDEpisodeDetailDataDTO: Decodable {
    let series: UHDMediaSummaryDTO
    let season: UHDSeasonCardDTO
    let episode: UHDEpisodeCardDTO
}

private struct UHDEpisodePageDTO: Decodable {
    let page: Int
    let pageSize: Int
    let total: Int
    let items: [UHDEpisodeCardDTO]

    enum CodingKeys: String, CodingKey {
        case page
        case pageSize = "page_size"
        case total, items
    }
}

private struct UHDCreditDTO: Decodable {
    let personId: String
    let name: String
    let role: String
    let character: String?
    let imageURL: String?

    enum CodingKeys: String, CodingKey {
        case personId = "person_id"
        case name, role, character
        case imageURL = "image_url"
    }
}

private struct UHDCreditsPageDTO: Decodable {
    let items: [UHDCreditDTO]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

struct UHDDolbyVisionDTO: Decodable {
    let versionMajor: Int?
    let versionMinor: Int?
    let profile: Int?
    let level: Int?
    let rpuPresent: Bool?
    let elPresent: Bool?
    let blPresent: Bool?
    let blCompatId: Int?

    enum CodingKeys: String, CodingKey {
        case versionMajor = "version_major"
        case versionMinor = "version_minor"
        case profile, level
        case rpuPresent = "rpu_present"
        case elPresent = "el_present"
        case blPresent = "bl_present"
        case blCompatId = "bl_compat_id"
    }
}

struct UHDAudioTrackDTO: Decodable {
    let index: Int
    let language: String?
    let title: String?
    let codecName: String?
    let profile: String?
    let bitRate: Int64?
    let bitDepth: Int?
    let channels: Int?
    let channelLayout: String?
    let sampleRate: String?
    let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case index, language, title, profile, channels
        case codecName = "codec_name"
        case bitRate = "bit_rate"
        case bitDepth = "bit_depth"
        case channelLayout = "channel_layout"
        case sampleRate = "sample_rate"
        case isDefault = "is_default"
    }
}

struct UHDSubtitleTrackDTO: Decodable {
    let index: Int
    let language: String?
    let title: String?
    let codecName: String?
    let isDefault: Bool
    let isForced: Bool

    enum CodingKeys: String, CodingKey {
        case index, language, title
        case codecName = "codec_name"
        case isDefault = "is_default"
        case isForced = "is_forced"
    }
}

struct UHDVideoAssetDTO: Decodable {
    let assetId: String
    let mediaId: String
    let episodeId: String?
    let name: String
    let displayName: String
    let container: String
    let duration: Int64
    let fileSize: Int64
    let bitRate: Int64
    let width: Int
    let height: Int
    let resolution: Int
    let encoding: String
    let profile: String?
    let videoBitRate: Int64?
    let pixFmt: String?
    let frameRate: String?
    let colorSpace: String?
    let colorTransfer: String?
    let colorPrimaries: String?
    let bitDepth: Int?
    let videoRange: String
    let dolbyVision: UHDDolbyVisionDTO?
    let audioTracks: [UHDAudioTrackDTO]
    let subtitleTracks: [UHDSubtitleTrackDTO]
    let playURL: String
    let downloadURL: String

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case mediaId = "media_id"
        case episodeId = "episode_id"
        case name
        case displayName = "display_name"
        case container, duration
        case fileSize = "file_size"
        case bitRate = "bit_rate"
        case width, height, resolution, encoding, profile
        case videoBitRate = "video_bit_rate"
        case pixFmt = "pix_fmt"
        case frameRate = "frame_rate"
        case colorSpace = "color_space"
        case colorTransfer = "color_transfer"
        case colorPrimaries = "color_primaries"
        case bitDepth = "bit_depth"
        case videoRange = "video_range"
        case dolbyVision = "dolby_vision"
        case audioTracks = "audio_tracks"
        case subtitleTracks = "subtitle_tracks"
        case playURL = "play_url"
        case downloadURL = "download_url"
    }
}

struct UHDSubtitleAssetDTO: Decodable {
    let assetId: String
    let mediaId: String
    let episodeId: String?
    let languages: [String]
    let displayName: String
    let name: String
    let format: String
    let playURL: String
    let downloadURL: String

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case mediaId = "media_id"
        case episodeId = "episode_id"
        case languages
        case displayName = "display_name"
        case name, format
        case playURL = "play_url"
        case downloadURL = "download_url"
    }
}

struct UHDAssetResponseDTO: Decodable {
    let videos: [UHDVideoAssetDTO]
    let subtitles: [UHDSubtitleAssetDTO]
}

extension UHDStreamClient {
    // MARK: - URL Resolution

    public func resolveAbsoluteImageURL(apiBase: String, relativeOrAbsolute: String?) -> String? {
        guard let raw = relativeOrAbsolute?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return raw
        }
        let base = normalizedAPIBase(apiBase)
        let path = raw.hasPrefix("/") ? raw : "/\(raw)"
        return base + path
    }

    func resolveAbsoluteMediaURL(resolvedBase: String, path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        let cleanBase = normalizedAPIBase(resolvedBase)
        let cleanPath = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return URL(string: cleanBase + cleanPath)
    }

    // MARK: - Item Details, Seasons, Episodes & Credits

    private func fetchItemDetailByKind(
        server: EmbyServerConfig,
        itemId: String,
        mediaKind: String
    ) async throws -> EmbyItem {
        if mediaKind == "episode" {
            let req = try makeRequest(
                baseURL: apiBase(for: server),
                path: "/api/v1/stream/episodes/\(itemId)",
                token: server.accessToken
            )
            let data = try await performRequest(UHDEpisodeDetailDataDTO.self, request: req, priority: .normal)
            return mapEpisode(
                data.episode,
                seriesId: data.series.id,
                seriesName: data.series.title,
                originalTitle: data.series.originTitle,
                seasonNumber: data.season.seasonNumber,
                posterFallback: data.season.posterURL ?? data.series.posterURL,
                fanartFallback: data.series.fanartURL,
                logoFallback: data.series.logoURL,
                server: server
            )
        } else if mediaKind == "tv" {
            let req = try makeRequest(
                baseURL: apiBase(for: server),
                path: "/api/v1/stream/tv/\(itemId)",
                token: server.accessToken
            )
            let dto = try await performRequest(UHDMediaDetailDTO.self, request: req, priority: .normal)
            return mapDetail(dto, server: server)
        } else {
            let req = try makeRequest(
                baseURL: apiBase(for: server),
                path: "/api/v1/stream/movies/\(itemId)",
                token: server.accessToken
            )
            let dto = try await performRequest(UHDMediaDetailDTO.self, request: req, priority: .normal)
            return mapDetail(dto, server: server)
        }
    }

    public func fetchItemDetail(server: EmbyServerConfig, item: EmbyItem) async throws -> EmbyItem {
        let explicitKind = item.uhdMediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let initialKind = resolveItemType(item)
        do {
            return try await fetchItemDetailByKind(server: server, itemId: item.id, mediaKind: initialKind)
        } catch EmbyClientError.httpStatus(404, let msg) {
            // Only probe alternate endpoints when caller passed an ambiguous stub without explicit uhdMediaType
            guard explicitKind == nil || explicitKind?.isEmpty == true else {
                throw EmbyClientError.httpStatus(404, msg)
            }
            for fallbackKind in ["episode", "movie", "tv"] where fallbackKind != initialKind {
                if let resolved = try? await fetchItemDetailByKind(server: server, itemId: item.id, mediaKind: fallbackKind) {
                    return resolved
                }
            }
            throw EmbyClientError.httpStatus(404, msg)
        }
    }

    public func fetchSeasons(server: EmbyServerConfig, tvId: String) async throws -> [EmbyItem] {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v1/stream/tv/\(tvId)/seasons",
            token: server.accessToken
        )
        let data = try await performRequest(UHDItemsOnlyDTO<UHDSeasonCardDTO>.self, request: req, priority: .normal)
        let apiBase = apiBase(for: server)
        return data.items.map { s in
            let fallbackTitle = s.seasonNumber == 0 ? L10n.t("media.season.specials", "特别篇") : L10n.f("media.season.numbered", "第 %@ 季", String(describing: s.seasonNumber))
            return EmbyItem(
                id: s.id,
                name: (s.title?.isEmpty == false) ? s.title! : fallbackTitle,
                serverId: server.canonicalServerTag,
                type: "Season",
                overview: s.description,
                isFolder: true,
                seriesId: s.mediaId,
                indexNumber: s.seasonNumber,
                childCount: s.totalEpisodes,
                userData: EmbyUserData(played: s.userState.played),
                uhdPosterURL: resolveAbsoluteImageURL(apiBase: apiBase, relativeOrAbsolute: s.posterURL),
                uhdMediaType: "season"
            )
        }
    }

    public func fetchSeasonEpisodes(
        server: EmbyServerConfig,
        tvId: String,
        seasonId: String,
        seasonNumber: Int? = nil,
        seriesName: String? = nil,
        originalTitle: String? = nil,
        posterFallback: String? = nil,
        fanartFallback: String? = nil,
        logoFallback: String? = nil,
        page: Int = 1,
        pageSize: Int = 100,
        fetchAllPages: Bool = true
    ) async throws -> (items: [EmbyItem], total: Int) {
        let clampedPage = max(1, page)
        let clampedPageSize = max(1, min(100, pageSize))

        func fetchSinglePage(_ pageNum: Int) async throws -> UHDEpisodePageDTO {
            let req = try makeRequest(
                baseURL: apiBase(for: server),
                path: "/api/v1/stream/tv/\(tvId)/seasons/\(seasonId)/episodes",
                queryItems: [
                    URLQueryItem(name: "page", value: "\(pageNum)"),
                    URLQueryItem(name: "page_size", value: "\(clampedPageSize)")
                ],
                token: server.accessToken
            )
            return try await performRequest(UHDEpisodePageDTO.self, request: req, priority: .normal)
        }

        let firstPage = try await fetchSinglePage(clampedPage)
        var allItems = firstPage.items.map { ep in
            mapEpisode(
                ep,
                seriesId: tvId,
                seriesName: seriesName,
                originalTitle: originalTitle,
                seasonNumber: seasonNumber,
                posterFallback: posterFallback,
                fanartFallback: fanartFallback,
                logoFallback: logoFallback,
                server: server
            )
        }

        if fetchAllPages && clampedPage == 1 && firstPage.total > allItems.count {
            let total = max(0, firstPage.total)
            let quotient = total / clampedPageSize
            let remainder = total % clampedPageSize
            let pageCount = quotient + (remainder == 0 ? 0 : 1)
            let totalPages = min(20, pageCount)
            if totalPages >= 2 {
                var seenIds = Set(allItems.map(\.id))
                for nextPage in 2...totalPages {
                    let pageData = try await fetchSinglePage(nextPage)
                    if pageData.items.isEmpty { break }
                    let mapped = pageData.items.map { ep in
                        mapEpisode(
                            ep,
                            seriesId: tvId,
                            seriesName: seriesName,
                            originalTitle: originalTitle,
                            seasonNumber: seasonNumber,
                            posterFallback: posterFallback,
                            fanartFallback: fanartFallback,
                            logoFallback: logoFallback,
                            server: server
                        )
                    }
                    for ep in mapped where seenIds.insert(ep.id).inserted {
                        allItems.append(ep)
                    }
                    if allItems.count >= firstPage.total { break }
                }
                allItems.sort { ($0.indexNumber ?? 0) < ($1.indexNumber ?? 0) }
            }
        }

        return (allItems, firstPage.total)
    }

    public func fetchCredits(
        server: EmbyServerConfig,
        mediaId: String,
        role: String? = nil,
        limit: Int = 30,
        cursor: String? = nil
    ) async throws -> [EmbyPerson] {
        var qItems = [URLQueryItem(name: "limit", value: "\(max(1, min(100, limit)))")]
        if let role, !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            qItems.append(URLQueryItem(name: "role", value: role.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let cursor, !cursor.isEmpty {
            qItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v1/stream/media/\(mediaId)/credits",
            queryItems: qItems,
            token: server.accessToken
        )
        let data = try await performRequest(UHDCreditsPageDTO.self, request: req, priority: .normal)
        let apiBase = apiBase(for: server)
        return data.items.map { c in
            let embyRole: String
            switch c.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "director": embyRole = "Director"
            case "writer", "screenplay": embyRole = "Writer"
            case "producer", "executive producer": embyRole = "Producer"
            case "composer": embyRole = "Composer"
            default: embyRole = "Actor"
            }
            return EmbyPerson(
                id: c.personId,
                name: c.name,
                role: c.character,
                type: embyRole,
                primaryImageTag: nil,
                uhdImageURL: resolveAbsoluteImageURL(apiBase: apiBase, relativeOrAbsolute: c.imageURL)
            )
        }
    }

    // MARK: - Assets & Playback Resolution

    private func selectedDomainLine(for server: EmbyServerConfig) -> ServerLineInfo? {
        if let selectedId = server.selectedLineId,
           let line = server.backupLines.first(where: { $0.id == selectedId }),
           line.domainId?.isEmpty == false {
            return line
        }
        return server.backupLines.first(where: { $0.domainId?.isEmpty == false })
    }

    private func shouldSkipDomainRefresh(after error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        if let clientErr = error as? EmbyClientError {
            switch clientErr {
            case .unauthorized: return true
            case .httpStatus(let code, _) where code == 401 || code == 429: return true
            default: break
            }
        }
        return false
    }

    public func fetchAssetMediaSources(server: EmbyServerConfig, item: EmbyItem) async throws -> [MediaSourceInfo] {
        let itemKind = resolveItemType(item)
        let isEpisode = (itemKind == "episode")
        let assetPath = isEpisode
            ? "/api/v1/stream/episodes/\(item.id)/assets"
            : "/api/v1/stream/movies/\(item.id)/assets"
        let assetReq = try makeRequest(
            baseURL: apiBase(for: server),
            path: assetPath,
            token: server.accessToken,
            timeout: 15
        )
        let assets = try await fetchAssetsSingleFlight(
            server: server, itemKind: itemKind, itemId: item.id, request: assetReq, playbackPriority: false)
        return assets.videos.map { mapVideoAsset($0, resolvedBase: apiBase(for: server)) }
    }

    public func resolvePlaybackResource(
        server: EmbyServerConfig,
        item: EmbyItem,
        preferredSourceId: String? = nil,
        preferredPreset: PreferredVersionPreset = .higherBitrate,
        enable302Cache: Bool = true
    ) async throws -> ResolvedPlaybackResource {
        let itemKind = resolveItemType(item)
        let isEpisode = (itemKind == "episode")
        let assetPath = isEpisode
            ? "/api/v1/stream/episodes/\(item.id)/assets"
            : "/api/v1/stream/movies/\(item.id)/assets"
        let activeBase = apiBase(for: server)
        let assetReq = try makeRequest(
            baseURL: activeBase,
            path: assetPath,
            token: server.accessToken,
            timeout: 15
        )

        let knownLine = selectedDomainLine(for: server)

        let cachedAssets = await UHDAssetResponseCache.shared.get(serverId: server.id, itemType: itemKind, itemId: item.id)
        // Spec: /resolve returns Cache-Control: no-store -> always resolve fresh per playback/download round.
        // Known line: /resolve runs in parallel with /assets. Cold path (no synced line): /domains + /resolve
        // run as one chain, still in parallel with /assets, instead of serially after it.
        let usedKnownLine = knownLine?.domainId?.isEmpty == false
        async let domainResultTask: Result<URL, Error> = {
            do {
                if let knownLine, let domainId = knownLine.domainId, !domainId.isEmpty {
                    let url = try await resolvePlaybackDomain(
                        server: server,
                        domainId: domainId,
                        apiBaseOverride: knownLine.url,
                        cacheTTL: 0
                    )
                    return .success(url)
                }
                let fetched = try await fetchPlaybackDomains(server: server)
                let preferred = UHDModuleEndpoints.pickPreferredDefaultLine(from: fetched, loggedInBaseURL: activeBase) ?? fetched.first
                guard let firstId = preferred?.domainId, !firstId.isEmpty else {
                    throw EmbyClientError.noPlayableStream
                }
                let url = try await resolvePlaybackDomain(
                    server: server,
                    domainId: firstId,
                    apiBaseOverride: preferred?.url,
                    cacheTTL: 0
                )
                return .success(url)
            } catch {
                return .failure(error)
            }
        }()

        let assets: UHDAssetResponseDTO
        if let cachedAssets {
            assets = cachedAssets
        } else {
            assets = try await fetchAssetsSingleFlight(
                server: server, itemKind: itemKind, itemId: item.id, request: assetReq, playbackPriority: true)
        }
        guard !assets.videos.isEmpty else {
            throw EmbyClientError.noPlayableStream
        }

        let resolvedBase: String
        switch await domainResultTask {
        case .success(let resolved):
            resolvedBase = resolved.absoluteString
        case .failure(let error):
            guard usedKnownLine, !shouldSkipDomainRefresh(after: error) else {
                throw error
            }
            // Spec: 404 (or unreachable API_BASE) -> refresh domain list (falling back to UHD_BASE) and re-resolve.
            let refreshed = try await fetchPlaybackDomains(server: server)
            let fallbackLine = UHDModuleEndpoints.pickPreferredDefaultLine(from: refreshed, loggedInBaseURL: activeBase) ?? refreshed.first
            guard let fallbackId = fallbackLine?.domainId, !fallbackId.isEmpty else {
                throw error
            }
            resolvedBase = try await resolvePlaybackDomain(
                server: server,
                domainId: fallbackId,
                apiBaseOverride: fallbackLine?.url,
                cacheTTL: 0
            ).absoluteString
        }

        let mediaSources = assets.videos.map { mapVideoAsset($0, resolvedBase: resolvedBase) }
        let selectedVideoDTO: UHDVideoAssetDTO
        let selectedSource: MediaSourceInfo

        if let preferredSourceId,
           let idx = assets.videos.firstIndex(where: { $0.assetId == preferredSourceId }) {
            selectedVideoDTO = assets.videos[idx]
            selectedSource = mediaSources[idx]
        } else if let preferred = mediaSources.preferredSource(for: preferredPreset),
                  let idx = assets.videos.firstIndex(where: { $0.assetId == preferred.id }) {
            selectedVideoDTO = assets.videos[idx]
            selectedSource = mediaSources[idx]
        } else {
            selectedVideoDTO = assets.videos[0]
            selectedSource = mediaSources[0]
        }

        guard let originStreamURL = resolveAbsoluteMediaURL(resolvedBase: resolvedBase, path: selectedVideoDTO.playURL) else {
            throw EmbyClientError.noPlayableStream
        }
        let downloadURL = resolveAbsoluteMediaURL(resolvedBase: resolvedBase, path: selectedVideoDTO.downloadURL)

        var resolvedStreamURL = originStreamURL
        var routeSuffix = ""
        if enable302Cache {
            let cacheKey = EmbyClient.redirectCacheKey(
                serverId: server.id,
                itemId: item.id,
                mediaSourceId: selectedSource.id,
                baseURL: resolvedBase
            )
            if let cachedRedirect = await RedirectCacheStore.shared.cachedRedirect(for: cacheKey) {
                resolvedStreamURL = cachedRedirect
                routeSuffix = " · 302缓存命中"
            }
        }

        let defaultAudioLang = selectedVideoDTO.audioTracks.first(where: \.isDefault)?.language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? selectedVideoDTO.audioTracks.first(where: { !($0.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.language?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        let isoForBucket: (SubtitleLanguageBucket) -> String? = { bucket in
            switch bucket {
            case .simplifiedChinese: return "zh-CN"
            case .traditionalChinese: return "zh-TW"
            case .chineseGeneral: return "chi"
            case .english: return "eng"
            case .japanese: return "jpn"
            case .korean: return "kor"
            case .french: return "fra"
            case .german: return "deu"
            case .spanish: return "spa"
            case .russian: return "rus"
            case .italian: return "ita"
            case .portuguese: return "por"
            case .thai: return "tha"
            case .arabic: return "ara"
            case .hindi: return "hin"
            case .danish: return "dan"
            case .swedish: return "swe"
            case .norwegian: return "nor"
            case .finnish: return "fin"
            case .other: return nil
            }
        }
        let subtitleItems: [SubtitleResourceItem] = assets.subtitles.compactMap { sub in
            guard let url = resolveAbsoluteMediaURL(resolvedBase: resolvedBase, path: sub.playURL) else { return nil }
            let trimmedLangs = sub.languages
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let formattedLangs = trimmedLangs.map { $0.lowercased() == "original" ? L10n.t("uhd.audio.originalLanguage", "原版") : $0 }
            let langSuffix = formattedLangs.isEmpty ? "" : " (\(formattedLangs.joined(separator: ",")))"
            let rawName = sub.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseName = (!rawName.isEmpty && !sub.displayName.localizedCaseInsensitiveContains(rawName))
                ? "\(sub.displayName) · \(rawName)"
                : sub.displayName
            let resolvedLanguage: String?
            if trimmedLangs.count == 1 && trimmedLangs[0].lowercased() == "original" {
                let nameBucket = SubtitleLanguageBucket.detect(language: nil, title: rawName)
                resolvedLanguage = isoForBucket(nameBucket) ?? ((defaultAudioLang?.isEmpty == false) ? defaultAudioLang : "original")
            } else {
                let joined = trimmedLangs.joined(separator: ",")
                resolvedLanguage = joined.isEmpty ? nil : joined
            }
            return SubtitleResourceItem(
                name: "\(baseName)\(langSuffix)",
                url: url,
                streamIndex: nil,
                codec: sub.format,
                language: resolvedLanguage,
                isExternal: true
            )
        }

        var headers = ["User-Agent": "Donby/\(appVersion) (macOS; UHDNow Client)"]
        if !server.accessToken.isEmpty {
            headers["Authorization"] = server.accessToken
        }
        return ResolvedPlaybackResource(
            streamURL: resolvedStreamURL,
            originStreamURL: originStreamURL,
            downloadURL: downloadURL,
            headers: headers,
            playSessionId: selectedVideoDTO.assetId,
            mediaSource: selectedSource,
            subtitleURLs: subtitleItems,
            isDirectStream: true,
            routeNote: "UHD 原生直连 · \(selectedVideoDTO.displayName)\(routeSuffix)"
        )
    }

    public enum PlaybackReportKind: String, Sendable {
        case progress
        case stopped
        case finished
    }

    public func reportPlayback(
        server: EmbyServerConfig,
        kind: PlaybackReportKind,
        item: EmbyItem,
        assetId: String,
        positionSeconds: Double
    ) async {
        guard !assetId.isEmpty else { return }
        let itemType = resolveItemType(item) == "episode" ? "episode" : "movie"
        let clampedMs = max(0, min(604_800_000, Int64(positionSeconds * 1000.0)))
        let payload: [String: Any] = [
            "item_type": itemType,
            "item_id": item.id,
            "asset_id": assetId,
            "position_ms": clampedMs
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = try? makeRequest(
                baseURL: apiBase(for: server),
                path: "/api/v1/stream/playback/\(kind.rawValue)",
                method: "POST",
                token: server.accessToken,
                bodyData: body,
                timeout: 10
              ) else { return }
        try? await performAction(request: req, priority: .playback)
    }
}
