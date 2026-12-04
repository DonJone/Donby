import Foundation
import DonbyCore

/// Resolves TMDB Movie Collections and cross-server Emby/Jellyfin/UHDNow matches
/// with a `DONBY_HOME`-isolated persistent cache (`tmdb_collections_v1.json`).
public actor TMDBCollectionService {
    public static let shared = TMDBCollectionService()

    private struct CachedMovieCollectionLink: Codable {
        let collectionId: Int?
        let cachedAt: Date
    }

    private struct CachedTMDBCollection: Codable {
        let snapshot: TMDBCollectionSnapshot
        let cachedAt: Date
    }

    private struct DiskCacheEnvelope: Codable {
        var version: Int = 1
        var movieToCollectionId: [Int: CachedMovieCollectionLink] = [:]
        var collections: [Int: CachedTMDBCollection] = [:]
    }

    private struct CrossServerMatchCacheEntry {
        let matchesByTmdbId: [Int: [SeriesCollectionServerMatch]]
        let expiresAt: Date
    }

    private struct TMDBMovieDetailDTO: Decodable {
        struct BelongsToCollectionDTO: Decodable {
            let id: Int; let name: String?; let posterPath: String?; let backdropPath: String?
            enum CodingKeys: String, CodingKey {
                case id, name, posterPath = "poster_path", backdropPath = "backdrop_path"
            }
        }
        let id: Int?; let belongsToCollection: BelongsToCollectionDTO?
        enum CodingKeys: String, CodingKey { case id, belongsToCollection = "belongs_to_collection" }
    }

    private struct TMDBCollectionDetailDTO: Decodable {
        struct PartDTO: Decodable {
            let id: Int; let title: String?; let name: String?; let originalTitle: String?; let originalName: String?
            let overview: String?; let releaseDate: String?; let firstAirDate: String?
            let posterPath: String?; let backdropPath: String?; let voteAverage: Double?; let mediaType: String?
            enum CodingKeys: String, CodingKey {
                case id, title, name, overview, originalTitle = "original_title", originalName = "original_name"
                case releaseDate = "release_date", firstAirDate = "first_air_date"
                case posterPath = "poster_path", backdropPath = "backdrop_path"
                case voteAverage = "vote_average", mediaType = "media_type"
            }
        }
        let id: Int; let name: String; let originalName: String?; let overview: String?
        let posterPath: String?; let backdropPath: String?; let parts: [PartDTO]?
        enum CodingKeys: String, CodingKey {
            case id, name, overview, parts, originalName = "original_name"
            case posterPath = "poster_path", backdropPath = "backdrop_path"
        }
    }

    private static let hitTTL: TimeInterval = 14 * 24 * 3600
    private static let negativeHitTTL: TimeInterval = 3 * 24 * 3600
    private static let crossServerMatchTTL: TimeInterval = 10 * 60

    private let session: URLSession
    private let apiBaseURL: String
    private let cacheFileURL: URL
    private let apiKeyProvider: @Sendable () -> String

    private var diskCacheLoaded = false
    private var diskCache = DiskCacheEnvelope()
    private var flushTask: Task<Void, Never>?
    private var crossServerMatchCache: [String: CrossServerMatchCacheEntry] = [:]

    public init(
        session: URLSession = DonbyNetworkSession.sharedURLSession,
        apiBaseURL: String = "https://api.themoviedb.org/3",
        cacheFileURL: URL? = nil,
        apiKeyProvider: @escaping @Sendable () -> String = { TMDBPublicConfig.apiKey }
    ) {
        self.session = session
        self.apiBaseURL = apiBaseURL.hasSuffix("/") ? String(apiBaseURL.dropLast()) : apiBaseURL
        self.cacheFileURL = cacheFileURL ?? DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("tmdb_collections_v1.json")
        self.apiKeyProvider = apiKeyProvider
    }

    // MARK: - Public API

    /// Resolves the TMDB Collection containing `tmdbId` (movie), using disk cache with 14-day hit TTL
    /// and 3-day negative-hit TTL.
    public func resolveCollectionForMovie(tmdbId: Int) async -> TMDBCollectionSnapshot? {
        guard tmdbId > 0 else { return nil }
        loadCacheIfNeeded()
        let now = Date()

        if let link = diskCache.movieToCollectionId[tmdbId] {
            let ttl = (link.collectionId != nil) ? Self.hitTTL : Self.negativeHitTTL
            if now.timeIntervalSince(link.cachedAt) < ttl {
                guard let collectionId = link.collectionId else { return nil }
                if let cachedCollection = validCachedCollection(id: collectionId, now: now) {
                    return cachedCollection
                }
                if let fetched = await fetchTMDBCollection(collectionId: collectionId) {
                    storeCollection(fetched, now: now)
                    return fetched
                }
                return nil
            }
        }

        guard let movieResult = await fetchMovieCollectionId(tmdbId: tmdbId) else {
            return nil
        }

        guard let collectionId = movieResult else {
            diskCache.movieToCollectionId[tmdbId] = CachedMovieCollectionLink(collectionId: nil, cachedAt: now)
            scheduleDiskFlush()
            return nil
        }

        if let cachedCollection = validCachedCollection(id: collectionId, now: now) {
            diskCache.movieToCollectionId[tmdbId] = CachedMovieCollectionLink(collectionId: collectionId, cachedAt: now)
            scheduleDiskFlush()
            return cachedCollection
        }

        guard let fetched = await fetchTMDBCollection(collectionId: collectionId) else {
            return nil
        }
        diskCache.movieToCollectionId[tmdbId] = CachedMovieCollectionLink(collectionId: collectionId, cachedAt: now)
        storeCollection(fetched, now: now)
        return fetched
    }

    /// Resolves a unified `SeriesCollectionInfo` for either an Emby BoxSet item or a regular Movie/Series item,
    /// concurrently combining native Emby/Jellyfin BoxSet membership (Scheme A) and TMDB Collection +
    /// cross-server library matching (Scheme B).
    public func resolveCollectionForItem(
        item: EmbyItem,
        server: EmbyServerConfig?,
        allLoggedInServers: [EmbyServerConfig]
    ) async -> SeriesCollectionInfo? {
        if item.isBoxSet {
            return await resolveForBoxSetItem(item, server: server)
        }

        let isStandardEmbyServer: Bool = {
            guard let server, server.isLoggedIn, !server.userId.isEmpty else { return false }
            if server.type == .uhdNative && DonbyMediaServiceRegistry.shared.isRegistered(.uhdNative) {
                return false
            }
            return true
        }()

        let movieTmdbId: Int? = (!item.isSeries && !item.isEpisode) ? item.tmdbIntId : nil

        async let boxSetsTask: [EmbyItem] = {
            guard isStandardEmbyServer, let server else { return [] }
            return await EmbyClient.shared.fetchBoxSetsContaining(server: server, itemId: item.id)
        }()

        async let tmdbTask: TMDBCollectionSnapshot? = {
            guard let movieTmdbId else { return nil }
            return await self.resolveCollectionForMovie(tmdbId: movieTmdbId)
        }()

        let (boxSets, tmdbSnapshot) = await (boxSetsTask, tmdbTask)
        let primaryBoxSet = boxSets.first

        var boxSetChildren: [EmbyItem] = []
        if let primaryBoxSet, let server, isStandardEmbyServer {
            boxSetChildren = (try? await EmbyClient.shared.fetchBoxSetItems(server: server, boxSetId: primaryBoxSet.id)) ?? []
        }

        let validTmdb: TMDBCollectionSnapshot? = (tmdbSnapshot?.parts.count ?? 0) >= 2 ? tmdbSnapshot : nil
        if primaryBoxSet == nil && validTmdb == nil {
            return nil
        }

        var crossServerMatches: [Int: [SeriesCollectionServerMatch]] = [:]
        if let validTmdb {
            let candidateServers = deduplicatedLoggedInServers(primary: server, all: allLoggedInServers)
            crossServerMatches = await resolveCrossServerMatches(
                tmdb: validTmdb,
                originItem: item,
                originServer: server,
                boxSetChildren: boxSetChildren,
                candidateServers: candidateServers
            )
        } else if let server, let tmdbId = item.tmdbIntId {
            crossServerMatches[tmdbId] = [
                SeriesCollectionServerMatch(serverId: server.id, serverName: server.cardDisplayTitle, item: item)
            ]
        }

        let merged = SeriesCollectionMatcher.mergeCollection(
            tmdb: validTmdb,
            embyBoxSet: primaryBoxSet,
            embyBoxSetChildren: boxSetChildren,
            embyServer: server,
            crossServerMatchesByTmdbId: crossServerMatches,
            primaryServerId: server?.id
        )

        if primaryBoxSet == nil && merged.parts.count < 2 {
            return nil
        }
        return merged
    }

    // MARK: - Cache Management

    public func diskCacheSizeBytes() -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFileURL.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    public func pruneIfNeeded(maxBytes: Int64) {
        loadCacheIfNeeded()
        let now = Date()
        diskCache.movieToCollectionId = diskCache.movieToCollectionId.filter { _, link in
            let ttl = (link.collectionId != nil) ? Self.hitTTL : Self.negativeHitTTL
            return now.timeIntervalSince(link.cachedAt) < ttl
        }
        diskCache.collections = diskCache.collections.filter { _, entry in
            now.timeIntervalSince(entry.cachedAt) < Self.hitTTL
        }

        if maxBytes <= 0 {
            diskCache = DiskCacheEnvelope()
            flushDiskCacheImmediately()
            return
        }

        if diskCacheSizeBytes() > maxBytes {
            let sortedCollections = diskCache.collections.sorted { $0.value.cachedAt < $1.value.cachedAt }
            let removeCount = max(1, sortedCollections.count / 2)
            for (key, _) in sortedCollections.prefix(removeCount) {
                diskCache.collections.removeValue(forKey: key)
            }
            let validCollectionIds = Set(diskCache.collections.keys)
            diskCache.movieToCollectionId = diskCache.movieToCollectionId.filter { _, link in
                guard let cid = link.collectionId else { return false }
                return validCollectionIds.contains(cid)
            }
        }
        flushDiskCacheImmediately()
    }

    public func clearCache() {
        flushTask?.cancel()
        flushTask = nil
        diskCacheLoaded = true
        diskCache = DiskCacheEnvelope()
        crossServerMatchCache.removeAll()
        try? FileManager.default.removeItem(at: cacheFileURL)
    }

    public func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        flushDiskCacheImmediately()
    }

    // MARK: - Internal Helpers

    private func resolveForBoxSetItem(_ boxSet: EmbyItem, server: EmbyServerConfig?) async -> SeriesCollectionInfo? {
        guard let server, server.isLoggedIn, !server.userId.isEmpty else { return nil }
        if server.type == .uhdNative && DonbyMediaServiceRegistry.shared.isRegistered(.uhdNative) {
            return nil
        }

        let children = (try? await EmbyClient.shared.fetchBoxSetItems(server: server, boxSetId: boxSet.id)) ?? []
        var enrichedBoxSet = boxSet
        let hasOverview = !(boxSet.overview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !hasOverview,
           let sampleTmdbId = children.compactMap(\.tmdbIntId).first,
           let tmdb = await resolveCollectionForMovie(tmdbId: sampleTmdbId) {
            enrichedBoxSet = boxSet.withOverviewFallback(tmdb.overview)
        }

        return SeriesCollectionMatcher.mergeCollection(
            tmdb: nil,
            embyBoxSet: enrichedBoxSet,
            embyBoxSetChildren: children,
            embyServer: server,
            crossServerMatchesByTmdbId: [:],
            primaryServerId: server.id
        )
    }

    private func resolveCrossServerMatches(
        tmdb: TMDBCollectionSnapshot,
        originItem: EmbyItem,
        originServer: EmbyServerConfig?,
        boxSetChildren: [EmbyItem],
        candidateServers: [EmbyServerConfig]
    ) async -> [Int: [SeriesCollectionServerMatch]] {
        let serverIdsKey = candidateServers.map { $0.id.uuidString }.sorted().joined(separator: ",")
        let cacheKey = "\(tmdb.id)|\(serverIdsKey)"
        let now = Date()

        var results: [Int: [SeriesCollectionServerMatch]]
        if let cached = crossServerMatchCache[cacheKey], cached.expiresAt > now {
            results = cached.matchesByTmdbId
        } else {
            results = [:]
            let boxSetTmdbIds = Set(boxSetChildren.compactMap(\.tmdbIntId))

            struct LookupWork: Sendable {
                let partId: Int
                let server: EmbyServerConfig
            }

            var workItems: [LookupWork] = []
            for part in tmdb.parts {
                for srv in candidateServers {
                    if let originServer, srv.id == originServer.id, originItem.tmdbIntId == part.id {
                        continue
                    }
                    if let originServer, srv.id == originServer.id, boxSetTmdbIds.contains(part.id) {
                        continue
                    }
                    workItems.append(LookupWork(partId: part.id, server: srv))
                }
            }

            let maxConcurrency = 6
            await withTaskGroup(of: (Int, [SeriesCollectionServerMatch]).self) { group in
                var index = 0
                while index < min(maxConcurrency, workItems.count) {
                    let work = workItems[index]
                    index += 1
                    group.addTask {
                        let matches = await Self.searchServerByTmdbId(server: work.server, tmdbId: work.partId)
                        return (work.partId, matches)
                    }
                }

                while let (partId, matches) = await group.next() {
                    if !matches.isEmpty {
                        results[partId, default: []].append(contentsOf: matches)
                    }
                    if index < workItems.count {
                        let work = workItems[index]
                        index += 1
                        group.addTask {
                            let nextMatches = await Self.searchServerByTmdbId(server: work.server, tmdbId: work.partId)
                            return (work.partId, nextMatches)
                        }
                    }
                }
            }

            crossServerMatchCache[cacheKey] = CrossServerMatchCacheEntry(
                matchesByTmdbId: results,
                expiresAt: now.addingTimeInterval(Self.crossServerMatchTTL)
            )
        }

        // Always seed originItem so the currently opened movie is immediately matched on its own server.
        if let originServer, let originTmdbId = originItem.tmdbIntId {
            var existing = results[originTmdbId] ?? []
            let originMatch = SeriesCollectionServerMatch(
                serverId: originServer.id,
                serverName: originServer.cardDisplayTitle,
                item: originItem
            )
            if !existing.contains(where: { $0.serverId == originServer.id && $0.item.id == originItem.id }) {
                existing.insert(originMatch, at: 0)
                results[originTmdbId] = existing
            }
        }

        return results
    }

    private static func searchServerByTmdbId(
        server: EmbyServerConfig,
        tmdbId: Int
    ) async -> [SeriesCollectionServerMatch] {
        let serverName = server.cardDisplayTitle
        if let provider = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
            let items = await provider.searchByTmdbId(server: server, tmdbId: tmdbId, mediaType: "movie")
            let verified = items.filter { $0.tmdbIntId == nil || $0.tmdbIntId == tmdbId }
            return verified.map {
                SeriesCollectionServerMatch(serverId: server.id, serverName: serverName, item: $0)
            }
        }
        let items = await EmbyClient.shared.fetchItemsByTmdbId(server: server, tmdbId: tmdbId, includeItemTypes: "Movie")
        return items.map {
            SeriesCollectionServerMatch(serverId: server.id, serverName: serverName, item: $0)
        }
    }

    private func deduplicatedLoggedInServers(
        primary: EmbyServerConfig?,
        all: [EmbyServerConfig]
    ) -> [EmbyServerConfig] {
        var result: [EmbyServerConfig] = []
        var seen: Set<UUID> = []
        if let primary, primary.isLoggedIn, seen.insert(primary.id).inserted {
            result.append(primary)
        }
        for srv in all where srv.isLoggedIn && seen.insert(srv.id).inserted {
            result.append(srv)
        }
        return result
    }

    // MARK: - TMDB HTTP Requests

    /// Returns `.some(collectionId)` on hit, `.some(nil)` on confirmed standalone movie / 404,
    /// or `nil` on transient network/5xx error (never poisons negative cache).
    private func fetchMovieCollectionId(tmdbId: Int) async -> Int?? {
        guard let url = makeTMDBURL(path: "/movie/\(tmdbId)", language: "zh-CN") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 {
                return .some(nil)
            }
            guard (200...299).contains(http.statusCode) else { return nil }
            let dto = try JSONDecoder().decode(TMDBMovieDetailDTO.self, from: data)
            return .some(dto.belongsToCollection?.id)
        } catch {
            return nil
        }
    }

    private func fetchTMDBCollection(collectionId: Int) async -> TMDBCollectionSnapshot? {
        guard let zhDTO = await fetchTMDBCollectionDTO(collectionId: collectionId, language: "zh-CN") else {
            return nil
        }
        var resolvedOverview = zhDTO.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedOverview?.isEmpty ?? true {
            if let enDTO = await fetchTMDBCollectionDTO(collectionId: collectionId, language: "en-US"),
               let enOverview = enDTO.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
               !enOverview.isEmpty {
                resolvedOverview = enOverview
            } else {
                resolvedOverview = nil
            }
        }

        let parts: [TMDBCollectionPartSnapshot] = (zhDTO.parts ?? []).map { p in
            let title = p.title ?? p.name ?? p.originalTitle ?? p.originalName ?? ""
            let origTitle = p.originalTitle ?? p.originalName
            let relDate = p.releaseDate ?? p.firstAirDate
            return TMDBCollectionPartSnapshot(
                id: p.id,
                title: title,
                originalTitle: origTitle,
                overview: p.overview,
                releaseDate: relDate,
                posterPath: p.posterPath,
                backdropPath: p.backdropPath,
                voteAverage: p.voteAverage,
                mediaType: p.mediaType
            )
        }

        return TMDBCollectionSnapshot(
            id: zhDTO.id,
            name: zhDTO.name,
            originalName: zhDTO.originalName,
            overview: resolvedOverview,
            posterPath: zhDTO.posterPath,
            backdropPath: zhDTO.backdropPath,
            parts: parts
        )
    }

    private func fetchTMDBCollectionDTO(collectionId: Int, language: String) async -> TMDBCollectionDetailDTO? {
        guard let url = makeTMDBURL(path: "/collection/\(collectionId)", language: language) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(TMDBCollectionDetailDTO.self, from: data)
        } catch {
            return nil
        }
    }

    private func makeTMDBURL(path: String, language: String) -> URL? {
        let key = apiKeyProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        guard var comps = URLComponents(string: "\(apiBaseURL)\(path)") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "api_key", value: key),
            URLQueryItem(name: "language", value: language)
        ]
        return comps.url
    }

    // MARK: - Disk Persistence

    private func validCachedCollection(id: Int, now: Date) -> TMDBCollectionSnapshot? {
        guard let entry = diskCache.collections[id] else { return nil }
        guard now.timeIntervalSince(entry.cachedAt) < Self.hitTTL else { return nil }
        return entry.snapshot
    }

    private func storeCollection(_ snapshot: TMDBCollectionSnapshot, now: Date) {
        diskCache.collections[snapshot.id] = CachedTMDBCollection(snapshot: snapshot, cachedAt: now)
        for part in snapshot.parts {
            diskCache.movieToCollectionId[part.id] = CachedMovieCollectionLink(collectionId: snapshot.id, cachedAt: now)
        }
        scheduleDiskFlush()
    }

    private func loadCacheIfNeeded() {
        guard !diskCacheLoaded else { return }
        diskCacheLoaded = true
        guard let data = try? Data(contentsOf: cacheFileURL),
              let decoded = try? JSONDecoder().decode(DiskCacheEnvelope.self, from: data) else {
            return
        }
        diskCache = decoded
    }

    private func scheduleDiskFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.flushDiskCacheImmediately()
        }
    }

    private func flushDiskCacheImmediately() {
        do {
            let dir = cacheFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(diskCache)
            try data.write(to: cacheFileURL, options: .atomic)
        } catch {
            // Non-fatal cache write failure; in-memory state remains valid.
        }
    }
}
