import Foundation
import DonbyCore

/// Fetches and caches multi-platform ratings across professional critic and audience platforms
/// (Metacritic, Rotten Tomatoes Critics/Audience, Letterboxd, RogerEbert, IMDb + exact votes,
/// Trakt + votes, TMDB + votes, Douban, plus major awards & production countries) for home hero
/// curation and hero poster badges.
///
/// Zero-key automatic pipeline (works out-of-the-box with no user configuration):
/// 1. TMDB Public API (`TMDBPublicConfig.apiKey`, Emby/Kodi public key) for `tmdb`, `tmdbVotes`,
///    `imdbId` bridging, `wikidataId`, and `production_countries` / `origin_country`.
/// 2. IMDb official daily public dataset (`IMDbOfficialRatingsStore`) for exact `imdb` + `imdbVotes`.
/// 3. Stremio Cinemeta (`v3-cinemeta.strem.io`) for `awardsSummary`, `countries`, and `imdb` fallback.
/// 4. Wikidata batch API (`wbgetentities`) for `P444` review scores and verified slugs
///    (`P1258` Rotten Tomatoes, `P1712` Metacritic, `P6127` Letterboxd, `P4529` Douban).
/// 5. Direct verified platform fetches: Rotten Tomatoes (Tomatometer + Popcornmeter), Metacritic,
///    Letterboxd, Douban, and Trakt API v2 (when Trakt is connected in `TraktCredentialStore`).
/// 6. Optional MDBList batch override when `DONBY_MDBLIST_API_KEY` (or legacy key) is present.
public actor MultiPlatformRatingService {
    public static let shared = MultiPlatformRatingService()

    private static let cacheTTL: TimeInterval = 14 * 24 * 3600
    private var memoryCache: [String: MultiPlatformRatings] = [:]
    private var didLoadDiskCache = false

    let session: URLSession
    private let imdbRatingsStore: IMDbOfficialRatingsStore
    private let traktClientIdProvider: @Sendable () -> String?
    private let tmdbAPIKeyProvider: @Sendable () -> String
    private let customCacheFileURL: URL?

    public init(
        session: URLSession? = nil,
        imdbRatingsStore: IMDbOfficialRatingsStore = .shared,
        traktClientIdProvider: @escaping @Sendable () -> String? = {
            let id = TraktCredentialStore.shared.load().clientId.trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        },
        tmdbAPIKeyProvider: @escaping @Sendable () -> String = { TMDBPublicConfig.apiKey },
        cacheFileURL: URL? = nil
    ) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4.5
            cfg.timeoutIntervalForResource = 9.0
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
        self.imdbRatingsStore = imdbRatingsStore
        self.traktClientIdProvider = traktClientIdProvider
        self.tmdbAPIKeyProvider = tmdbAPIKeyProvider
        self.customCacheFileURL = cacheFileURL
    }

    // MARK: - Cache Keys

    public nonisolated static func canonicalCacheKey(for item: EmbyItem, resolvedImdbId: String? = nil) -> String? {
        if let tmdb = resolvedProviderId(in: item.providerIds, key: "tmdb"), Int(tmdb) != nil {
            let kind = item.isSeries ? "show" : "movie"
            return "tmdb:\(kind):\(tmdb)"
        }
        if let imdb = resolvedImdbId ?? resolvedProviderId(in: item.providerIds, key: "imdb") {
            let clean = imdb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean.hasPrefix("tt") { return "imdb:\(clean)" }
        }
        if let douban = resolvedProviderId(in: item.providerIds, key: "douban") {
            let clean = douban.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return "douban:\(clean)" }
        }
        return nil
    }

    public nonisolated static func resolvedProviderId(in providerIds: [String: String]?, key: String) -> String? {
        guard let providerIds else { return nil }
        let lowerTarget = key.lowercased()
        for (k, v) in providerIds {
            if k.lowercased() == lowerTarget {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    // MARK: - Public API

    /// Returns any already-cached multi-platform ratings mapped by `EmbyItem.id`.
    public func cachedRatingsByItemId(
        for items: [EmbyItem],
        resolvedImdbIds: [String: String] = [:]
    ) -> [String: MultiPlatformRatings] {
        loadDiskCacheIfNeeded()
        let now = Date()
        var result: [String: MultiPlatformRatings] = [:]
        for item in items {
            let bridgedImdb = resolvedImdbIds[item.id]?.lowercased()
            if let key = Self.canonicalCacheKey(for: item, resolvedImdbId: bridgedImdb),
               let entry = memoryCache[key],
               now.timeIntervalSince(entry.fetchedAt) < Self.cacheTTL {
                result[item.id] = entry
                continue
            }
            if let imdb = bridgedImdb ?? Self.resolvedProviderId(in: item.providerIds, key: "imdb")?.lowercased(),
               imdb.hasPrefix("tt"),
               let entry = memoryCache["imdb:\(imdb)"],
               now.timeIntervalSince(entry.fetchedAt) < Self.cacheTTL {
                result[item.id] = entry
                continue
            }
            if let douban = Self.resolvedProviderId(in: item.providerIds, key: "douban"),
               let entry = memoryCache["douban:\(douban)"],
               now.timeIntervalSince(entry.fetchedAt) < Self.cacheTTL {
                result[item.id] = entry
            }
        }
        return result
    }

    /// Returns a single cached rating entry if fresh.
    public func cachedRating(
        for item: EmbyItem,
        resolvedImdbId: String? = nil
    ) -> MultiPlatformRatings? {
        let map = cachedRatingsByItemId(
            for: [item],
            resolvedImdbIds: resolvedImdbId.map { [item.id: $0] } ?? [:]
        )
        return map[item.id]
    }

    /// Enriches a single item (e.g. opened in DetailView or focused in MainCarouselView)
    /// and returns its merged multi-platform ratings.
    public func enrichRating(
        for item: EmbyItem,
        mdblistAPIKey: String? = nil,
        resolvedImdbId: String? = nil
    ) async -> MultiPlatformRatings? {
        let map = await enrichRatings(
            for: [item],
            mdblistAPIKey: mdblistAPIKey,
            resolvedImdbIds: resolvedImdbId.map { [item.id: $0] } ?? [:],
            maxFetchCount: 1
        )
        return map[item.id]
    }

    /// Enriches uncached or legacy-v2 hero candidates across all zero-key sources,
    /// returning the combined map keyed by `EmbyItem.id`.
    public func enrichRatings(
        for items: [EmbyItem],
        mdblistAPIKey: String? = nil,
        resolvedImdbIds: [String: String] = [:],
        maxFetchCount: Int = 40
    ) async -> [String: MultiPlatformRatings] {
        loadDiskCacheIfNeeded()
        let now = Date()
        let resolvedKey = resolveAPIKey(mdblistAPIKey)
        let tmdbAPIKey = tmdbAPIKeyProvider().trimmingCharacters(in: .whitespacesAndNewlines)

        var candidates: [EnrichmentCandidate] = []
        var seenKeys = Set<String>()

        func effectiveImdb(for item: EmbyItem) -> String? {
            if let bridged = resolvedImdbIds[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               bridged.hasPrefix("tt") {
                return bridged
            }
            if let native = Self.resolvedProviderId(in: item.providerIds, key: "imdb")?.lowercased(),
               native.hasPrefix("tt") {
                return native
            }
            return nil
        }

        for item in items {
            let imdb = effectiveImdb(for: item)
            guard let key = Self.canonicalCacheKey(for: item, resolvedImdbId: imdb) else { continue }
            if let existing = memoryCache[key], now.timeIntervalSince(existing.fetchedAt) < Self.cacheTTL {
                if !existing.needsEnrichmentUpgrade(hasMDBListKey: resolvedKey != nil) {
                    continue
                }
            }
            guard seenKeys.insert(key).inserted else { continue }
            if candidates.count >= maxFetchCount { break }

            let tmdbId = Self.resolvedProviderId(in: item.providerIds, key: "tmdb").flatMap(Int.init)
            let doubanId = Self.resolvedProviderId(in: item.providerIds, key: "douban")
            let existing = memoryCache[key]
            candidates.append(
                EnrichmentCandidate(
                    item: item,
                    cacheKey: key,
                    isSeries: item.isSeries,
                    tmdbId: tmdbId,
                    imdbId: imdb ?? existing?.imdbId?.lowercased(),
                    wikidataId: existing?.wikidataId,
                    doubanId: doubanId
                )
            )
        }

        guard !candidates.isEmpty else {
            return cachedRatingsByItemId(for: items, resolvedImdbIds: resolvedImdbIds)
        }

        var workingByKey: [String: MultiPlatformRatings] = [:]
        var verifiedKeys = Set<String>()
        for c in candidates {
            workingByKey[c.cacheKey] = memoryCache[c.cacheKey] ?? MultiPlatformRatings(
                imdbId: c.imdbId,
                wikidataId: c.wikidataId,
                fetchedAt: now
            )
        }

        // 1. Optional MDBList batch + TMDB `/find` for IMDb-only items (parallel)
        let findTargets = candidates.filter { $0.tmdbId == nil && $0.imdbId != nil }
        async let findResultsTask: [String: Int] = tmdbAPIKey.isEmpty || findTargets.isEmpty
            ? [:]
            : fetchTMDBFindIds(targets: findTargets, apiKey: tmdbAPIKey)

        if let apiKey = resolvedKey {
            let movieTmdbIds = candidates.compactMap { !$0.isSeries ? $0.tmdbId : nil }
            let showTmdbIds = candidates.compactMap { $0.isSeries ? $0.tmdbId : nil }
            let imdbOnlyIds = candidates.compactMap { $0.tmdbId == nil ? $0.imdbId : nil }
            async let mTask = movieTmdbIds.isEmpty ? [:] : fetchMDBListBatch(mediaType: "movie", tmdbIds: movieTmdbIds, apiKey: apiKey)
            async let sTask = showTmdbIds.isEmpty ? [:] : fetchMDBListBatch(mediaType: "show", tmdbIds: showTmdbIds, apiKey: apiKey)
            async let iTask = imdbOnlyIds.isEmpty ? [:] : fetchMDBListImdbBatch(imdbIds: imdbOnlyIds, apiKey: apiKey)
            let (mMap, sMap, iMap) = await (mTask, sTask, iTask)
            for idx in candidates.indices {
                let key = candidates[idx].cacheKey
                if let tid = candidates[idx].tmdbId {
                    let dto = candidates[idx].isSeries ? sMap[tid] : mMap[tid]
                    if let dto {
                        workingByKey[key] = mergeRatings(existing: workingByKey[key], incoming: dto, markMDBList: true, now: now)
                        verifiedKeys.insert(key)
                    }
                } else if let iid = candidates[idx].imdbId, let dto = iMap[iid] {
                    workingByKey[key] = mergeRatings(existing: workingByKey[key], incoming: dto, markMDBList: true, now: now)
                    verifiedKeys.insert(key)
                }
            }
        }

        let foundTmdbByKey = await findResultsTask
        for idx in candidates.indices {
            if candidates[idx].tmdbId == nil, let found = foundTmdbByKey[candidates[idx].cacheKey] {
                candidates[idx].tmdbId = found
            }
        }

        // 2. TMDB Public API (Emby public key): vote_average, vote_count, imdb_id, wikidata_id, countries
        let tmdbTargets = candidates.filter { $0.tmdbId != nil }
        if !tmdbAPIKey.isEmpty && !tmdbTargets.isEmpty {
            let tmdbDetails = await fetchTMDBDetails(targets: tmdbTargets, apiKey: tmdbAPIKey)
            for idx in candidates.indices {
                let key = candidates[idx].cacheKey
                guard let info = tmdbDetails[key] else { continue }
                if candidates[idx].imdbId == nil, let discoveredImdb = info.imdbId {
                    candidates[idx].imdbId = discoveredImdb
                }
                if candidates[idx].wikidataId == nil, let discoveredQid = info.wikidataId {
                    candidates[idx].wikidataId = discoveredQid
                }
                var mp = workingByKey[key] ?? MultiPlatformRatings(fetchedAt: now)
                if let score = info.voteAverage { mp.tmdb = score }
                if let votes = info.voteCount { mp.tmdbVotes = votes }
                if mp.imdbId == nil, let iid = info.imdbId { mp.imdbId = iid }
                if mp.wikidataId == nil, let qid = info.wikidataId { mp.wikidataId = qid }
                if (mp.countries?.isEmpty ?? true), let c = info.countries, !c.isEmpty { mp.countries = c }
                mp.fetchedAt = now
                workingByKey[key] = mp
                verifiedKeys.insert(key)
            }
        }

        // 3. IMDb Official Dataset + Cinemeta + Wikidata Batch API (parallel)
        let imdbIdsToLookup = Array(Set(candidates.compactMap(\.imdbId)))
        let cinemetaTargets: [(cacheKey: String, imdbId: String, isSeries: Bool)] = candidates.compactMap { c in
            guard let imdb = c.imdbId else { return nil }
            let cur = workingByKey[c.cacheKey]
            let needsMeta = cur?.awardsSummary == nil || (cur?.countries?.isEmpty ?? true) || cur?.imdb == nil
            return needsMeta ? (c.cacheKey, imdb, c.isSeries) : nil
        }.prefix(min(24, maxFetchCount)).map { $0 }
        let wikidataIds = Array(Set(candidates.compactMap(\.wikidataId)))

        async let officialImdbTask = imdbIdsToLookup.isEmpty
            ? [:]
            : imdbRatingsStore.lookup(imdbIds: imdbIdsToLookup)
        async let cinemetaTask = cinemetaTargets.isEmpty
            ? [:]
            : fetchCinemetaMetadata(targets: cinemetaTargets)
        async let wikidataTask = wikidataIds.isEmpty
            ? [:]
            : fetchWikidataEntities(qids: wikidataIds)

        let (officialMap, cinemetaMap, wikidataMap) = await (officialImdbTask, cinemetaTask, wikidataTask)

        for idx in candidates.indices {
            let key = candidates[idx].cacheKey
            var mp = workingByKey[key] ?? MultiPlatformRatings(fetchedAt: now)
            var updated = false

            if let iid = candidates[idx].imdbId, let official = officialMap[iid] {
                mp.imdb = official.rating
                mp.imdbVotes = official.votes
                mp.imdbId = iid
                updated = true
            }
            if let meta = cinemetaMap[key] {
                if mp.imdb == nil, let score = meta.imdb { mp.imdb = score }
                if let awards = meta.awardsSummary, !awards.isEmpty { mp.awardsSummary = awards }
                if (mp.countries?.isEmpty ?? true), let c = meta.countries, !c.isEmpty { mp.countries = c }
                if mp.imdbId == nil { mp.imdbId = meta.imdbId }
                updated = true
            }
            if let qid = candidates[idx].wikidataId, let wd = wikidataMap[qid] {
                if mp.rottenTomatoesCritics == nil, let rt = wd.rtCriticsScore { mp.rottenTomatoesCritics = rt }
                if mp.metacritic == nil, let mc = wd.metacriticScore { mp.metacritic = mc }
                if mp.imdb == nil, let im = wd.imdbScore { mp.imdb = im }
                if mp.letterboxd == nil, let lb = wd.letterboxdScore { mp.letterboxd = lb }
                if mp.rogerEbert == nil, let re = wd.rogerEbertScore { mp.rogerEbert = re }
                candidates[idx].rtSlug = wd.rtSlug
                candidates[idx].mcSlug = wd.mcSlug
                candidates[idx].lbSlug = wd.lbSlug
                if candidates[idx].doubanId == nil { candidates[idx].doubanId = wd.doubanId }
                updated = true
            }

            if updated {
                mp.fetchedAt = now
                workingByKey[key] = mp
                verifiedKeys.insert(key)
            }
        }

        // 4. Direct Verified Rating Platforms: RT (Critics + Audience), Metacritic, Letterboxd, Douban, Trakt
        let directCap = maxFetchCount <= 1 ? 1 : min(16, maxFetchCount)
        let rtTargets = candidates.compactMap { c -> (String, String)? in
            guard let slug = c.rtSlug else { return nil }
            let mp = workingByKey[c.cacheKey]
            guard mp?.rottenTomatoesCritics == nil || mp?.rottenTomatoesAudience == nil else { return nil }
            return (c.cacheKey, slug)
        }.prefix(directCap).map { $0 }

        let mcTargets = candidates.compactMap { c -> (String, String)? in
            guard let slug = c.mcSlug, workingByKey[c.cacheKey]?.metacritic == nil else { return nil }
            return (c.cacheKey, slug)
        }.prefix(directCap).map { $0 }

        let lbTargets = candidates.compactMap { c -> (String, String)? in
            guard !c.isSeries, let slug = c.lbSlug, workingByKey[c.cacheKey]?.letterboxd == nil else { return nil }
            return (c.cacheKey, slug)
        }.prefix(directCap).map { $0 }

        let doubanTargets = candidates.compactMap { c -> (String, String)? in
            guard let did = c.doubanId, workingByKey[c.cacheKey]?.douban == nil else { return nil }
            return (c.cacheKey, did)
        }.prefix(directCap).map { $0 }

        let traktClientId = traktClientIdProvider()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let traktTargets: [(cacheKey: String, isSeries: Bool, lookupId: String)] = {
            guard let traktClientId, !traktClientId.isEmpty else { return [] }
            return candidates.compactMap { c in
                guard workingByKey[c.cacheKey]?.trakt == nil else { return nil }
                guard let lookup = c.imdbId ?? c.tmdbId.map(String.init) else { return nil }
                return (c.cacheKey, c.isSeries, lookup)
            }.prefix(directCap).map { $0 }
        }()

        async let rtTask = rtTargets.isEmpty ? [:] : fetchRottenTomatoesScores(targets: rtTargets)
        async let mcTask = mcTargets.isEmpty ? [:] : fetchMetacriticScores(targets: mcTargets)
        async let lbTask = lbTargets.isEmpty ? [:] : fetchLetterboxdScores(targets: lbTargets)
        async let doubanTask = doubanTargets.isEmpty ? [:] : fetchDoubanScores(targets: doubanTargets)
        async let traktTask = (traktTargets.isEmpty || traktClientId == nil)
            ? [:]
            : fetchTraktScores(targets: traktTargets, clientId: traktClientId!)

        let (rtMap, mcMap, lbMap, doubanMap, traktMap) = await (rtTask, mcTask, lbTask, doubanTask, traktTask)

        var didMutate = false
        for c in candidates {
            let key = c.cacheKey
            guard var mp = workingByKey[key] else { continue }
            var hadDirectHit = false

            if let rt = rtMap[key] {
                if let cScore = rt.critics { mp.rottenTomatoesCritics = cScore }
                if let aScore = rt.audience { mp.rottenTomatoesAudience = aScore }
                hadDirectHit = true
            }
            if let mc = mcMap[key] {
                mp.metacritic = mc
                hadDirectHit = true
            }
            if let lb = lbMap[key] {
                mp.letterboxd = lb
                hadDirectHit = true
            }
            if let db = doubanMap[key] {
                mp.douban = db.score
                if (mp.countries?.isEmpty ?? true), let region = db.country, !region.isEmpty {
                    mp.countries = [region]
                }
                hadDirectHit = true
            }
            if let tr = traktMap[key] {
                mp.trakt = tr.percent
                if let v = tr.votes, v > 0 { mp.traktVotes = v }
                hadDirectHit = true
            }

            if hadDirectHit { verifiedKeys.insert(key) }
            guard verifiedKeys.contains(key) else { continue }

            mp.sourcesVersion = MultiPlatformRatings.currentSourcesVersion
            mp.fetchedAt = now

            var allKeys: [String] = [key]
            if let tid = c.tmdbId {
                let kind = c.isSeries ? "show" : "movie"
                allKeys.append("tmdb:\(kind):\(tid)")
            }
            if let iid = c.imdbId ?? mp.imdbId?.lowercased(), iid.hasPrefix("tt") {
                allKeys.append("imdb:\(iid)")
            }
            if let did = c.doubanId, !did.isEmpty {
                allKeys.append("douban:\(did)")
            }
            store(mp, keys: allKeys.map(Optional.some))
            didMutate = true
        }

        if didMutate {
            saveDiskCache()
        }

        return cachedRatingsByItemId(for: items, resolvedImdbIds: resolvedImdbIds)
    }

    // MARK: - Helpers & Disk Persistence

    func store(_ rating: MultiPlatformRatings, keys: [String?]) {
        for case let key? in keys where !key.isEmpty {
            memoryCache[key] = rating
        }
    }

    private func mergeRatings(
        existing: MultiPlatformRatings?,
        incoming: MultiPlatformRatings,
        markMDBList: Bool,
        now: Date
    ) -> MultiPlatformRatings {
        var merged = incoming
        if let existing {
            if merged.tmdb == nil { merged.tmdb = existing.tmdb }
            if (merged.tmdbVotes ?? 0) == 0 { merged.tmdbVotes = existing.tmdbVotes }
            if merged.imdb == nil { merged.imdb = existing.imdb }
            if (merged.imdbVotes ?? 0) == 0 { merged.imdbVotes = existing.imdbVotes }
            if merged.rottenTomatoesCritics == nil { merged.rottenTomatoesCritics = existing.rottenTomatoesCritics }
            if merged.rottenTomatoesAudience == nil { merged.rottenTomatoesAudience = existing.rottenTomatoesAudience }
            if merged.trakt == nil { merged.trakt = existing.trakt }
            if (merged.traktVotes ?? 0) == 0 { merged.traktVotes = existing.traktVotes }
            if merged.metacritic == nil { merged.metacritic = existing.metacritic }
            if merged.letterboxd == nil { merged.letterboxd = existing.letterboxd }
            if merged.rogerEbert == nil { merged.rogerEbert = existing.rogerEbert }
            if merged.douban == nil { merged.douban = existing.douban }
            if merged.awardsSummary == nil { merged.awardsSummary = existing.awardsSummary }
            if merged.countries == nil { merged.countries = existing.countries }
            if merged.imdbId == nil { merged.imdbId = existing.imdbId }
            if merged.wikidataId == nil { merged.wikidataId = existing.wikidataId }
        }
        if markMDBList { merged.mdblistFetched = true }
        merged.fetchedAt = now
        return merged
    }

    private func resolveAPIKey(_ configured: String?) -> String? {
        if let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        if let env = ProcessInfo.processInfo.environment["DONBY_MDBLIST_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return nil
    }

    private func cacheFileURL() -> URL {
        customCacheFileURL ?? DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("multi_platform_ratings_v2.json")
    }

    private func loadDiskCacheIfNeeded() {
        guard !didLoadDiskCache else { return }
        didLoadDiskCache = true
        let url = cacheFileURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: MultiPlatformRatings].self, from: data) else {
            return
        }
        let now = Date()
        memoryCache = decoded.filter { now.timeIntervalSince($0.value.fetchedAt) < Self.cacheTTL }
    }

    private func saveDiskCache() {
        let url = cacheFileURL()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(memoryCache) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func diskCacheSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFileURL().path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    public func clearCache() {
        memoryCache.removeAll()
        didLoadDiskCache = true
        try? FileManager.default.removeItem(at: cacheFileURL())
    }

    public func pruneIfNeeded(maxBytes: Int64) {
        guard maxBytes > 0, diskCacheSizeBytes() > maxBytes else { return }
        if memoryCache.isEmpty {
            didLoadDiskCache = false
        }
        loadDiskCacheIfNeeded()
        guard !memoryCache.isEmpty else { return }
        let sortedKeys = memoryCache.sorted { $0.value.fetchedAt < $1.value.fetchedAt }.map(\.key)
        var removedCount = 0
        let batchSize = max(1, sortedKeys.count / 4)
        for key in sortedKeys {
            memoryCache.removeValue(forKey: key)
            removedCount += 1
            if removedCount % batchSize == 0 || memoryCache.isEmpty {
                saveDiskCache()
                if diskCacheSizeBytes() <= maxBytes { break }
            }
        }
        if memoryCache.isEmpty {
            try? FileManager.default.removeItem(at: cacheFileURL())
        }
    }
}
