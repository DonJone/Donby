import Foundation
import DonbyCore

public enum WatchPartyMediaMatchResult: Sendable {
    case matched(EmbyItem)
    case manualMatchRequired(WatchPartyMediaDescriptor)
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
            localFilename: localFilename
        )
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
    /// - Tier 2: normalized TMDB/IMDb `providerIds` + Season/Episode query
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
        let remoteFingerprint = descriptor.serverFingerprint.flatMap {
            WatchPartyMediaDescriptor.normalizeServerFingerprint($0) ?? $0.lowercased()
        }

        // Tier 1: Same server fingerprint + direct itemId fetch
        if let localFingerprint,
           let remoteFingerprint,
           localFingerprint == remoteFingerprint,
           let itemId = descriptor.itemId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !itemId.isEmpty,
           let item = try? await client.fetchItemDetail(server: server, itemId: itemId) {
            return .matched(item)
        }

        let isEpisodeDescriptor = (descriptor.seasonNumber != nil && descriptor.episodeNumber != nil)
            || !(descriptor.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        // Tier 2: Normalized TMDB / IMDb providerIds + Season/Episode lookup
        let normalizedProviders = WatchPartyMediaDescriptor.normalizedProviderIds(descriptor.providerIds)
        let traktIds = TraktMediaIDs.from(providerIds: normalizedProviders)

        if let matched = await resolveByProviderIds(
            descriptor: descriptor,
            ids: traktIds,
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

    // MARK: - Tier 2 Helpers

    private static func resolveByProviderIds(
        descriptor: WatchPartyMediaDescriptor,
        ids: TraktMediaIDs,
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
