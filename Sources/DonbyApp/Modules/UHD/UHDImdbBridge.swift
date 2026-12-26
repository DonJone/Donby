#if canImport(DonbyUHDModule)
import Foundation
import DonbyCore
import DonbyNetwork
import DonbyUHDModule

/// Persistent `tmdbId -> imdbId` bridge for UHDNow summary items (which omit `imdbId` in list responses).
///
/// Lazily hydrates detail metadata for up to `maxCount` uncached hero candidates (max concurrency 4)
/// and caches results permanently inside `DonbyStoragePaths.cachesDirectoryURL` (`DONBY_HOME`-isolated)
/// so UHDNow home hero curation can query IMDb's official vote-count dataset and Cinemeta awards/countries.
actor UHDImdbBridge {
    static let shared = UHDImdbBridge()
    private static let maxCacheEntries = 2_000

    private struct PersistedCache: Codable {
        let order: [String]
        let map: [String: String]
    }

    private enum FetchOutcome: Sendable {
        case found(itemId: String, cacheKey: String, imdbId: String)
        case missing(itemId: String, cacheKey: String)
        case transientFailure
    }

    private var tmdbToImdb: [String: String] = [:]
    private var insertionOrder: [String] = []
    private var didLoad = false

    func resolveImdbIds(
        for items: [EmbyItem],
        server: EmbyServerConfig,
        maxCount: Int = 14
    ) async -> [String: String] {
        loadIfNeeded()
        var resolved: [String: String] = [:]
        var toFetch: [(item: EmbyItem, cacheKey: String)] = []
        var seenKeys = Set<String>()

        for item in items {
            if let existingImdb = MultiPlatformRatingService.resolvedProviderId(in: item.providerIds, key: "imdb"),
               existingImdb.lowercased().hasPrefix("tt") {
                resolved[item.id] = existingImdb.lowercased()
                continue
            }
            guard let tmdb = MultiPlatformRatingService.resolvedProviderId(in: item.providerIds, key: "tmdb") else {
                continue
            }
            let kind = item.isSeries ? "tv" : "movie"
            let key = "\(kind):\(tmdb)"
            if let cached = tmdbToImdb[key] {
                if cached.hasPrefix("tt") { resolved[item.id] = cached }
                continue
            }
            guard seenKeys.insert(key).inserted else { continue }
            if toFetch.count < maxCount {
                toFetch.append((item, key))
            }
        }

        guard !toFetch.isEmpty else { return resolved }

        let fetched = await withTaskGroup(of: FetchOutcome.self) { group in
            let maxConcurrent = 4
            var nextIdx = 0
            var outcomes: [FetchOutcome] = []

            func enqueue(_ entry: (item: EmbyItem, cacheKey: String)) {
                group.addTask {
                    do {
                        let detail = try await UHDStreamClient.shared.fetchItemDetail(server: server, item: entry.item)
                        let imdb = MultiPlatformRatingService.resolvedProviderId(in: detail.providerIds, key: "imdb")?.lowercased()
                        if let imdb, imdb.hasPrefix("tt") {
                            return .found(itemId: entry.item.id, cacheKey: entry.cacheKey, imdbId: imdb)
                        }
                        // API returned a valid detail payload with no IMDb ID.
                        return .missing(itemId: entry.item.id, cacheKey: entry.cacheKey)
                    } catch {
                        // Do not persist negative cache entries on transient/network/429/5xx errors.
                        return .transientFailure
                    }
                }
            }

            while nextIdx < min(maxConcurrent, toFetch.count) {
                enqueue(toFetch[nextIdx])
                nextIdx += 1
            }

            for await outcome in group {
                outcomes.append(outcome)
                if nextIdx < toFetch.count {
                    enqueue(toFetch[nextIdx])
                    nextIdx += 1
                }
            }
            return outcomes
        }

        var didMutate = false
        for outcome in fetched {
            switch outcome {
            case .found(let itemId, let cacheKey, let imdbId):
                storeEntry(key: cacheKey, value: imdbId)
                resolved[itemId] = imdbId
                didMutate = true
            case .missing(_, let cacheKey):
                storeEntry(key: cacheKey, value: "")
                didMutate = true
            case .transientFailure:
                break
            }
        }

        if didMutate { saveToDisk() }
        return resolved
    }

    func diskCacheSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFileURL().path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    func clearCache() {
        tmdbToImdb.removeAll()
        insertionOrder.removeAll()
        didLoad = true
        try? FileManager.default.removeItem(at: cacheFileURL())
    }

    private func storeEntry(key: String, value: String) {
        if tmdbToImdb[key] != nil {
            insertionOrder.removeAll { $0 == key }
        }
        tmdbToImdb[key] = value
        insertionOrder.append(key)
        trimToCapacity()
    }

    private func trimToCapacity() {
        while insertionOrder.count > Self.maxCacheEntries {
            let evicted = insertionOrder.removeFirst()
            tmdbToImdb.removeValue(forKey: evicted)
        }
    }

    private func cacheFileURL() -> URL {
        DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("uhd_tmdb_imdb_map_v1.json")
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let data = try? Data(contentsOf: cacheFileURL()) else { return }
        if let decoded = try? JSONDecoder().decode(PersistedCache.self, from: data) {
            tmdbToImdb = decoded.map
            insertionOrder = decoded.order.filter { decoded.map[$0] != nil }
            let known = Set(insertionOrder)
            for key in decoded.map.keys where !known.contains(key) {
                insertionOrder.append(key)
            }
            trimToCapacity()
        } else if let legacy = try? JSONDecoder().decode([String: String].self, from: data) {
            tmdbToImdb = legacy
            insertionOrder = Array(legacy.keys)
            trimToCapacity()
        }
    }

    private func saveToDisk() {
        let url = cacheFileURL()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = PersistedCache(order: insertionOrder, map: tmdbToImdb)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
#endif
