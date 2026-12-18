import Foundation
import DonbyCore

public enum WatchPartyMediaMatchResult: Sendable {
    case matched(EmbyItem)
    case manualMatchRequired(WatchPartyMediaDescriptor)
}

public enum WatchPartyMatchTier: String, Sendable, Equatable {
    case serverFingerprint
    case providerId
    case titleRuntime
}

public struct WatchPartyMultiServerMatch: Sendable {
    public let server: EmbyServerConfig
    public let item: EmbyItem
    public let tier: WatchPartyMatchTier
    public let confidence: Double

    public init(server: EmbyServerConfig, item: EmbyItem, tier: WatchPartyMatchTier, confidence: Double) {
        self.server = server
        self.item = item
        self.tier = tier
        self.confidence = confidence
    }
}

public struct WatchPartyMediaMatcher: Sendable {
    private static let ticksPerSecond: Int64 = 10_000_000
    private static let runtimeToleranceTicks: Int64 = 120 * 10_000_000

    public static func makeDescriptor(from item: EmbyItem, serverURL: String?) -> WatchPartyMediaDescriptor {
        let fingerprint = serverURL.flatMap { WatchPartyMediaDescriptor.normalizeServerFingerprint($0) }
        let normalizedProviders = WatchPartyMediaDescriptor.normalizedProviderIds(item.providerIds)
        let localFilename = item.path.flatMap { rawPath -> String? in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let name = URL(fileURLWithPath: trimmed).lastPathComponent
            return name.isEmpty ? nil : name
        }

        return WatchPartyMediaDescriptor(
            serverFingerprint: fingerprint,
            itemId: item.id,
            providerIds: normalizedProviders,
            seriesName: item.seriesName,
            seasonNumber: item.parentIndexNumber,
            episodeNumber: item.indexNumber,
            title: item.name,
            runtimeTicks: item.runTimeTicks,
            localFilename: localFilename,
            tvdbId: extractTvdbId(from: item.providerIds)
        )
    }

    /// Hashed, stable server identity (prefers server GUID, falls back to normalized host).
    public static func stableServerFingerprint(for server: EmbyServerConfig) -> String {
        let serverId = server.serverId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverId.isEmpty {
            return WatchPartySecurity.hashServerFingerprint(serverId)
        }
        let normalizedHost = WatchPartyMediaDescriptor.normalizeServerFingerprint(server.activeBaseURL) ?? server.activeBaseURL.lowercased()
        return WatchPartySecurity.hashServerFingerprint(normalizedHost)
    }

    private static func extractTvdbId(from providerIds: [String: String]?) -> String? {
        guard let providerIds else { return nil }
        for (key, value) in providerIds {
            let lowerKey = key.lowercased()
            if lowerKey == "tvdb" || lowerKey == "thetvdb" {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    public static func makeLocalDescriptor(
        url: URL,
        title: String,
        durationSeconds: Double?
    ) -> WatchPartyMediaDescriptor {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty
            ? url.deletingPathExtension().lastPathComponent
            : trimmedTitle
        let runtimeTicks: Int64?
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            runtimeTicks = Int64((durationSeconds * Double(ticksPerSecond)).rounded())
        } else {
            runtimeTicks = nil
        }

        return WatchPartyMediaDescriptor(
            serverFingerprint: nil,
            itemId: nil,
            providerIds: [:],
            seriesName: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            title: resolvedTitle,
            runtimeTicks: runtimeTicks,
            localFilename: url.lastPathComponent
        )
    }

    /// Resolves a media descriptor against a server URL when an authenticated `EmbyServerConfig`
    /// is not supplied. Because `EmbyClient` is stateless and requires `EmbyServerConfig` for API
    /// requests, use `resolve(_:using:server:serverURL:)` when a logged-in server config is available.
    public static func resolve(
        _ descriptor: WatchPartyMediaDescriptor,
        using client: EmbyClient,
        serverURL: String
    ) async -> WatchPartyMediaMatchResult {
        _ = client
        _ = serverURL
        return .manualMatchRequired(descriptor)
    }

    /// 3-tier resolution against an authenticated Emby/Jellyfin server:
    /// - Tier 1: normalized `serverFingerprint` match -> fetch `itemId`
    /// - Tier 2: normalized TMDB/IMDb/TVDB `providerIds` + Season/Episode query
    /// - Tier 3: title + `runtimeTicks` (+/-120s tolerance)
    public static func resolve(
        _ descriptor: WatchPartyMediaDescriptor,
        using client: EmbyClient,
        server: EmbyServerConfig,
        serverURL: String? = nil
    ) async -> WatchPartyMediaMatchResult {
        guard server.isLoggedIn, !server.userId.isEmpty else {
            return .manualMatchRequired(descriptor)
        }

        let effectiveServerURL = serverURL ?? server.activeBaseURL
        let localFingerprint = WatchPartyMediaDescriptor.normalizeServerFingerprint(effectiveServerURL)
        let localStableFingerprint = stableServerFingerprint(for: server)
        let remoteFingerprint = descriptor.serverFingerprint.flatMap {
            WatchPartyMediaDescriptor.normalizeServerFingerprint($0) ?? $0.lowercased()
        }
        let remoteIsHashed = descriptor.serverFingerprint.map {
            $0.hasPrefix("sha256:") || isHexHash24($0)
        } ?? false

        // Tier 1: Same server identity (hashed GUID or legacy host fingerprint) + direct itemId fetch
        let fingerprintMatches = (remoteIsHashed && descriptor.serverFingerprint == "sha256:\(localStableFingerprint)")
            || (remoteIsHashed && descriptor.serverFingerprint == localStableFingerprint)
            || (!remoteIsHashed && localFingerprint != nil && remoteFingerprint != nil && localFingerprint == remoteFingerprint)
        if fingerprintMatches,
           let itemId = descriptor.itemId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !itemId.isEmpty,
           let item = try? await client.fetchItemDetail(server: server, itemId: itemId) {
            return .matched(item)
        }

        let isEpisodeDescriptor = (descriptor.seasonNumber != nil && descriptor.episodeNumber != nil)
            || !(descriptor.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        // Tier 2: Normalized TMDB / IMDb / TVDB providerIds + Season/Episode lookup
        let normalizedProviders = WatchPartyMediaDescriptor.normalizedProviderIds(descriptor.providerIds)
        let traktIds = TraktMediaIDs.from(providerIds: normalizedProviders)
        let tvdbId = descriptor.tvdbId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyPublic ?? traktIds.tvdb.map { String($0) }

        if let matched = await resolveByProviderIds(
            descriptor: descriptor,
            ids: traktIds,
            tvdbId: tvdbId,
            isEpisode: isEpisodeDescriptor,
            client: client,
            server: server
        ) {
            return .matched(matched)
        }

        // Tier 3: Title + runtimeTicks (+/-120s tolerance)
        if let matched = await resolveByTitleAndRuntime(
            descriptor: descriptor,
            isEpisode: isEpisodeDescriptor,
            client: client,
            server: server
        ) {
            return .matched(matched)
        }

        return .manualMatchRequired(descriptor)
    }

    /// Scans multiple configured servers in priority order: `preferredServerId` -> server matching
    /// `descriptor.serverFingerprint` -> remaining configured servers. Fails safe per-server.
    public static func resolveAcrossServers(
        descriptor: WatchPartyMediaDescriptor,
        servers: [EmbyServerConfig],
        preferredServerId: String?,
        client: EmbyClient = .shared
    ) async -> WatchPartyMultiServerMatch? {
        let usableServers = servers.filter { $0.isLoggedIn && !$0.userId.isEmpty }
        guard !usableServers.isEmpty else { return nil }

        var orderedServers: [EmbyServerConfig] = []
        var seenIds = Set<UUID>()

        if let preferredServerId, let preferred = usableServers.first(where: { $0.id.uuidString == preferredServerId }) {
            orderedServers.append(preferred)
            seenIds.insert(preferred.id)
        }

        if let remoteFingerprint = descriptor.serverFingerprint, !remoteFingerprint.isEmpty {
            for server in usableServers where !seenIds.contains(server.id) {
                let stable = stableServerFingerprint(for: server)
                let isHashed = remoteFingerprint.hasPrefix("sha256:") || isHexHash24(remoteFingerprint)
                let matches = isHashed
                    ? (remoteFingerprint == "sha256:\(stable)" || remoteFingerprint == stable)
                    : (WatchPartyMediaDescriptor.normalizeServerFingerprint(server.activeBaseURL) == WatchPartyMediaDescriptor.normalizeServerFingerprint(remoteFingerprint))
                if matches {
                    orderedServers.append(server)
                    seenIds.insert(server.id)
                }
            }
        }

        for server in usableServers where !seenIds.contains(server.id) {
            orderedServers.append(server)
            seenIds.insert(server.id)
        }

        for server in orderedServers {
            let result = await resolve(descriptor, using: client, server: server)
            if case .matched(let item) = result {
                let tier: WatchPartyMatchTier
                let confidence: Double
                if item.id == descriptor.itemId {
                    tier = .serverFingerprint
                    confidence = 1.0
                } else if !(descriptor.providerIds.isEmpty) || descriptor.tvdbId != nil {
                    tier = .providerId
                    confidence = 0.85
                } else {
                    tier = .titleRuntime
                    confidence = 0.6
                }
                return WatchPartyMultiServerMatch(server: server, item: item, tier: tier, confidence: confidence)
            }
        }
        return nil
    }

    /// Matches a descriptor against already-downloaded local items (provider IDs first, then
    /// normalized title + season/episode + runtime tolerance).
    public static func resolveOfflineMatch(
        descriptor: WatchPartyMediaDescriptor,
        offlineItems: [EmbyItem]
    ) -> EmbyItem? {
        guard !offlineItems.isEmpty else { return nil }

        if let tvdbId = descriptor.tvdbId?.trimmingCharacters(in: .whitespacesAndNewlines), !tvdbId.isEmpty {
            if let hit = offlineItems.first(where: { extractTvdbId(from: $0.providerIds) == tvdbId }) {
                return hit
            }
        }
        let traktIds = TraktMediaIDs.from(providerIds: descriptor.providerIds)
        if traktIds.tmdb != nil || traktIds.imdb != nil {
            if let hit = offlineItems.first(where: { TraktMediaIDs.from(providerIds: $0.providerIds) == traktIds }) {
                return hit
            }
        }

        let normalizedTargetTitle = normalizeTitle(descriptor.title)
        let candidates = offlineItems.filter { item in
            let nameMatches = normalizeTitle(item.name) == normalizedTargetTitle
                || normalizeTitle(item.originalTitle ?? "") == normalizedTargetTitle
            guard nameMatches else { return false }
            if let targetSeason = descriptor.seasonNumber, let targetEpisode = descriptor.episodeNumber {
                return item.parentIndexNumber == targetSeason && item.indexNumber == targetEpisode
            }
            return isWithinRuntimeTolerance(item.runTimeTicks, targetTicks: descriptor.runtimeTicks)
        }
        return pickBestRuntimeMatch(from: candidates, targetTicks: descriptor.runtimeTicks)
    }

    /// Searches across all configured servers for a manual-match picker, skipping disabled/unauthenticated servers.
    public static func searchCandidates(
        query: String,
        servers: [EmbyServerConfig],
        preferredServerId: String?,
        limitPerServer: Int = 12,
        client: EmbyClient = .shared
    ) async -> [(server: EmbyServerConfig, item: EmbyItem)] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return [] }

        var orderedServers = servers.filter { $0.isLoggedIn && !$0.userId.isEmpty }
        if let preferredServerId, let idx = orderedServers.firstIndex(where: { $0.id.uuidString == preferredServerId }) {
            let preferred = orderedServers.remove(at: idx)
            orderedServers.insert(preferred, at: 0)
        }

        var results: [(server: EmbyServerConfig, item: EmbyItem)] = []
        for server in orderedServers {
            guard let response = try? await client.fetchItems(
                server: server,
                includeItemTypes: "Movie,Series,Episode,Video",
                searchTerm: trimmedQuery,
                limit: limitPerServer
            ) else { continue }
            for item in response.items {
                results.append((server: server, item: item))
            }
        }
        return results
    }

    // MARK: - Tier 2 Helpers

    private static func resolveByProviderIds(
        descriptor: WatchPartyMediaDescriptor,
        ids: TraktMediaIDs,
        tvdbId: String?,
        isEpisode: Bool,
        client: EmbyClient,
        server: EmbyServerConfig
    ) async -> EmbyItem? {
        if isEpisode {
            if let tmdb = ids.tmdb {
                let directEpisodes = await client.fetchItemsByTmdbId(
                    server: server,
                    tmdbId: tmdb,
                    includeItemTypes: "Episode"
                )
                if let hit = pickBestEpisode(from: directEpisodes, descriptor: descriptor) {
                    return hit
                }

                let seriesCandidates = await client.fetchItemsByTmdbId(
                    server: server,
                    tmdbId: tmdb,
                    includeItemTypes: "Series"
                )
                if let hit = await findEpisodeInSeries(seriesCandidates, descriptor: descriptor, client: client, server: server) {
                    return hit
                }
            }

            if let imdb = ids.imdb {
                let directEpisodes = await fetchItemsByImdbId(
                    client: client,
                    server: server,
                    imdbId: imdb,
                    includeItemTypes: "Episode"
                )
                if let hit = pickBestEpisode(from: directEpisodes, descriptor: descriptor) {
                    return hit
                }

                let seriesCandidates = await fetchItemsByImdbId(
                    client: client,
                    server: server,
                    imdbId: imdb,
                    includeItemTypes: "Series"
                )
                if let hit = await findEpisodeInSeries(seriesCandidates, descriptor: descriptor, client: client, server: server) {
                    return hit
                }
            }

            if let tvdbId {
                let directEpisodes = await fetchItemsByTvdbId(
                    client: client,
                    server: server,
                    tvdbId: tvdbId,
                    includeItemTypes: "Episode"
                )
                if let hit = pickBestEpisode(from: directEpisodes, descriptor: descriptor) {
                    return hit
                }

                let seriesCandidates = await fetchItemsByTvdbId(
                    client: client,
                    server: server,
                    tvdbId: tvdbId,
                    includeItemTypes: "Series"
                )
                if let hit = await findEpisodeInSeries(seriesCandidates, descriptor: descriptor, client: client, server: server) {
                    return hit
                }
            }
            return nil
        }

        if let tmdb = ids.tmdb {
            let movies = await client.fetchItemsByTmdbId(
                server: server,
                tmdbId: tmdb,
                includeItemTypes: "Movie"
            )
            if let hit = pickBestRuntimeMatch(from: movies, targetTicks: descriptor.runtimeTicks) {
                return hit
            }
        }

        if let imdb = ids.imdb {
            let movies = await fetchItemsByImdbId(
                client: client,
                server: server,
                imdbId: imdb,
                includeItemTypes: "Movie"
            )
            if let hit = pickBestRuntimeMatch(from: movies, targetTicks: descriptor.runtimeTicks) {
                return hit
            }
        }

        if let tvdbId {
            let movies = await fetchItemsByTvdbId(
                client: client,
                server: server,
                tvdbId: tvdbId,
                includeItemTypes: "Movie"
            )
            if let hit = pickBestRuntimeMatch(from: movies, targetTicks: descriptor.runtimeTicks) {
                return hit
            }
        }

        return nil
    }

    private static func fetchItemsByImdbId(
        client: EmbyClient,
        server: EmbyServerConfig,
        imdbId: String,
        includeItemTypes: String
    ) async -> [EmbyItem] {
        guard let normalizedTarget = TraktMediaIDs.normalizeIMDbId(imdbId) else { return [] }
        let query = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes),
            URLQueryItem(name: "AnyProviderIdEquals", value: "imdb.\(normalizedTarget)"),
            URLQueryItem(name: "Limit", value: "8")
        ] + EmbyClient.standardBrowseQueryItems

        guard let req = try? client.makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 10
        ),
              let resp = try? await client.requestJSON(EmbyItemsResponse.self, for: req) else {
            return []
        }

        return resp.items.filter { item in
            let itemIds = TraktMediaIDs.from(providerIds: item.providerIds)
            return itemIds.imdb == normalizedTarget
        }
    }

    private static func fetchItemsByTvdbId(
        client: EmbyClient,
        server: EmbyServerConfig,
        tvdbId: String,
        includeItemTypes: String
    ) async -> [EmbyItem] {
        let normalizedTarget = tvdbId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTarget.isEmpty else { return [] }
        let query = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes),
            URLQueryItem(name: "AnyProviderIdEquals", value: "tvdb.\(normalizedTarget)"),
            URLQueryItem(name: "Limit", value: "8")
        ] + EmbyClient.standardBrowseQueryItems

        guard let req = try? client.makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 10
        ),
              let resp = try? await client.requestJSON(EmbyItemsResponse.self, for: req) else {
            return []
        }

        return resp.items.filter { item in
            extractTvdbId(from: item.providerIds) == normalizedTarget
        }
    }

    // MARK: - Tier 3 Helpers

    private static func resolveByTitleAndRuntime(
        descriptor: WatchPartyMediaDescriptor,
        isEpisode: Bool,
        client: EmbyClient,
        server: EmbyServerConfig
    ) async -> EmbyItem? {
        if isEpisode,
           let seriesName = descriptor.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !seriesName.isEmpty,
           descriptor.seasonNumber != nil,
           descriptor.episodeNumber != nil {
            if let seriesResp = try? await client.fetchItems(
                server: server,
                includeItemTypes: "Series",
                searchTerm: seriesName,
                limit: 8
            ) {
                let normalizedTargetSeries = normalizeTitle(seriesName)
                let matchingSeries = seriesResp.items.filter { series in
                    normalizeTitle(series.name) == normalizedTargetSeries
                        || normalizeTitle(series.originalTitle ?? "") == normalizedTargetSeries
                }
                let pool = matchingSeries.isEmpty ? seriesResp.items : matchingSeries
                if let hit = await findEpisodeInSeries(pool, descriptor: descriptor, client: client, server: server, enforceRuntimeTolerance: true) {
                    return hit
                }
            }
        }

        let trimmedTitle = descriptor.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }

        guard let response = try? await client.fetchItems(
            server: server,
            includeItemTypes: isEpisode ? "Episode,Video" : "Movie,Video",
            searchTerm: trimmedTitle,
            limit: 12
        ) else {
            return nil
        }

        let normalizedTargetTitle = normalizeTitle(trimmedTitle)
        let titleMatches = response.items.filter { item in
            let nameMatch = normalizeTitle(item.name) == normalizedTargetTitle
                || normalizeTitle(item.originalTitle ?? "") == normalizedTargetTitle
            guard nameMatch else { return false }
            return isWithinRuntimeTolerance(item.runTimeTicks, targetTicks: descriptor.runtimeTicks)
        }

        return pickBestRuntimeMatch(from: titleMatches, targetTicks: descriptor.runtimeTicks)
    }

    private static func findEpisodeInSeries(
        _ seriesList: [EmbyItem],
        descriptor: WatchPartyMediaDescriptor,
        client: EmbyClient,
        server: EmbyServerConfig,
        enforceRuntimeTolerance: Bool = false
    ) async -> EmbyItem? {
        guard let targetSeason = descriptor.seasonNumber,
              let targetEpisode = descriptor.episodeNumber else {
            return nil
        }

        for series in seriesList.prefix(4) {
            guard let episodes = try? await client.fetchEpisodes(server: server, seriesId: series.id) else {
                continue
            }
            let candidates = episodes.filter { ep in
                ep.parentIndexNumber == targetSeason && ep.indexNumber == targetEpisode
            }
            if enforceRuntimeTolerance {
                let filtered = candidates.filter {
                    isWithinRuntimeTolerance($0.runTimeTicks, targetTicks: descriptor.runtimeTicks)
                }
                if let best = pickBestRuntimeMatch(from: filtered, targetTicks: descriptor.runtimeTicks) {
                    return best
                }
            } else if let best = pickBestRuntimeMatch(from: candidates, targetTicks: descriptor.runtimeTicks) {
                return best
            }
        }
        return nil
    }

    private static func pickBestEpisode(
        from episodes: [EmbyItem],
        descriptor: WatchPartyMediaDescriptor
    ) -> EmbyItem? {
        guard !episodes.isEmpty else { return nil }
        if let season = descriptor.seasonNumber, let episode = descriptor.episodeNumber {
            let exact = episodes.filter { $0.parentIndexNumber == season && $0.indexNumber == episode }
            if let best = pickBestRuntimeMatch(from: exact, targetTicks: descriptor.runtimeTicks) {
                return best
            }
        }
        return pickBestRuntimeMatch(from: episodes, targetTicks: descriptor.runtimeTicks)
    }

    private static func isWithinRuntimeTolerance(_ candidateTicks: Int64?, targetTicks: Int64?) -> Bool {
        guard let targetTicks, targetTicks > 0, let candidateTicks, candidateTicks > 0 else {
            return true
        }
        return abs(candidateTicks - targetTicks) <= runtimeToleranceTicks
    }

    private static func pickBestRuntimeMatch(from items: [EmbyItem], targetTicks: Int64?) -> EmbyItem? {
        guard !items.isEmpty else { return nil }
        guard let targetTicks, targetTicks > 0 else { return items.first }
        return items.min { lhs, rhs in
            let lDelta = lhs.runTimeTicks.map { abs($0 - targetTicks) } ?? Int64.max
            let rDelta = rhs.runTimeTicks.map { abs($0 - targetTicks) } ?? Int64.max
            return lDelta < rDelta
        }
    }

    private static func normalizeTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}

private extension String {
    var nilIfEmptyPublic: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private func isHexHash24(_ value: String) -> Bool {
    guard value.count == 24 else { return false }
    return value.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
}
