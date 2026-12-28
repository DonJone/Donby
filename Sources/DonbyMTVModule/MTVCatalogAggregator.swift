import Foundation
import DonbyCore

// MARK: - Aggregation Models & Query Filter

public enum MTVAggregationMode: Equatable, Hashable, Sendable {
    case aggregated
    case singleSource(sourceId: String?)
}

public struct MTVCatalogFilter: Equatable, Hashable, Sendable {
    public var contentKind: MTVContentKind?
    public var artistNormalizedName: String?
    public var searchQuery: String?
    public var sourceId: String?

    public init(
        contentKind: MTVContentKind? = nil,
        artistNormalizedName: String? = nil,
        searchQuery: String? = nil,
        sourceId: String? = nil
    ) {
        self.contentKind = contentKind
        self.artistNormalizedName = artistNormalizedName
        self.searchQuery = searchQuery
        self.sourceId = sourceId
    }
}

public struct MTVCatalogAggregationResult: Equatable, Sendable {
    public let mode: MTVAggregationMode
    public let allSources: [MTVSourceDescriptor]
    public let activeSources: [MTVSourceDescriptor]
    public let selectedSingleSourceId: String?
    public let items: [MTVMediaItem]
    public let artists: [MTVArtistSummary]
    public let sourceErrors: [String: String]

    public init(
        mode: MTVAggregationMode,
        allSources: [MTVSourceDescriptor],
        activeSources: [MTVSourceDescriptor],
        selectedSingleSourceId: String?,
        items: [MTVMediaItem],
        artists: [MTVArtistSummary],
        sourceErrors: [String: String] = [:]
    ) {
        self.mode = mode
        self.allSources = allSources
        self.activeSources = activeSources
        self.selectedSingleSourceId = selectedSingleSourceId
        self.items = items
        self.artists = artists
        self.sourceErrors = sourceErrors
    }
}

// MARK: - Cross-Server Aggregation & Single-Source Isolation Engine

public enum MTVCatalogAggregator {
    /// Default source priority order from highest preference to lowest.
    public static let defaultSourcePriorityOrder: [MTVSourceKind] = [
        .local,
        .uhd,
        .emby,
        .subsonic,
        .webdav,
        .m3u,
        .appleMusic
    ]

    /// Numeric priority score for a source kind (higher wins tie-breaks during deduplication).
    public static func sourcePriorityScore(
        for kind: MTVSourceKind,
        priorityOrder: [MTVSourceKind] = defaultSourcePriorityOrder
    ) -> Int {
        if let idx = priorityOrder.firstIndex(of: kind) {
            return (priorityOrder.count - idx) * 10
        }
        return 0
    }

    /// Evaluates metadata richness for deduplication ranking (chapters, artwork, qualityBadge, playback readiness).
    public static func metadataRichnessScore(for item: MTVMediaItem) -> Int {
        var score = 0

        if !item.chapters.isEmpty {
            score += 40 + min(item.chapters.count, 30)
        }
        if let artwork = item.artworkURL?.trimmingCharacters(in: .whitespacesAndNewlines), !artwork.isEmpty {
            score += 20
        }
        if let backdrop = item.backdropURL?.trimmingCharacters(in: .whitespacesAndNewlines), !backdrop.isEmpty {
            score += 10
        }
        if let quality = item.qualityBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !quality.isEmpty {
            score += 15
            let upper = quality.uppercased()
            let premiumTokens = ["4K", "2160", "UHD", "REMUX", "BLURAY", "BLU-RAY", "ISO", "ATMOS", "DOLBY", "LOSSLESS", "HI-RES", "HIRES", "FLAC", "DSD"]
            if premiumTokens.contains(where: { upper.contains($0) }) {
                score += 10
            }
        }
        if let codec = item.codecBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !codec.isEmpty {
            score += 5
        }
        if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
            score += 5
        }
        if let duration = item.durationSeconds, duration > 0 {
            score += 5
        }
        let hasDirectPlayback = (item.playbackHint.streamURLString?.isEmpty == false)
            || (item.playbackHint.localPath?.isEmpty == false)
            || (item.playbackHint.embyItemId?.isEmpty == false)
        if hasDirectPlayback {
            score += 15
        }
        return score
    }

    /// Resolves which single source ID should be active when `aggregateServers == false`.
    public static func resolveSingleSourceId(
        selectedSingleSourceId: String?,
        sources: [MTVSourceDescriptor],
        disabledSourceIds: Set<String> = []
    ) -> String? {
        let available = sources.filter(\.isAvailable)
        guard !available.isEmpty else { return nil }

        if let selected = selectedSingleSourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selected.isEmpty,
           available.contains(where: { $0.id == selected }) {
            return selected
        }

        if let firstEnabled = available.first(where: { !disabledSourceIds.contains($0.id) }) {
            return firstEnabled.id
        }
        return available.first?.id
    }

    /// Aggregates or isolates items according to `aggregateServers`, deduplicates cross-server items,
    /// and computes unified artist summaries.
    public static func aggregate(
        sources: [MTVSourceDescriptor],
        items: [MTVMediaItem],
        aggregateServers: Bool,
        disabledSourceIds: Set<String> = [],
        selectedSingleSourceId: String? = nil,
        priorityOrder: [MTVSourceKind] = defaultSourcePriorityOrder,
        sourceErrors: [String: String] = [:]
    ) -> MTVCatalogAggregationResult {
        let availableSources = sources.filter(\.isAvailable)

        if aggregateServers {
            let enabledSources = availableSources.filter { !disabledSourceIds.contains($0.id) }
            let enabledSourceIds = Set(enabledSources.map(\.id))
            let knownSourceIds = Set(sources.map(\.id))

            // Include items belonging to enabled sources. If `sources` was omitted by a pure caller,
            // fall back to checking `disabledSourceIds` directly.
            let eligibleItems = items.filter { item in
                guard !disabledSourceIds.contains(item.sourceId) else { return false }
                if knownSourceIds.isEmpty {
                    return true
                }
                return enabledSourceIds.contains(item.sourceId)
            }

            let deduped = deduplicateItems(eligibleItems, priorityOrder: priorityOrder)
            let artists = buildArtistSummaries(from: deduped, sourceOrder: enabledSources.map(\.id))

            return MTVCatalogAggregationResult(
                mode: .aggregated,
                allSources: sources,
                activeSources: enabledSources,
                selectedSingleSourceId: resolveSingleSourceId(
                    selectedSingleSourceId: selectedSingleSourceId,
                    sources: sources,
                    disabledSourceIds: disabledSourceIds
                ),
                items: deduped,
                artists: artists,
                sourceErrors: sourceErrors
            )
        } else {
            let resolvedId = resolveSingleSourceId(
                selectedSingleSourceId: selectedSingleSourceId,
                sources: sources,
                disabledSourceIds: disabledSourceIds
            )
            let activeSources = resolvedId.flatMap { targetId in
                availableSources.filter { $0.id == targetId }
            } ?? []

            let isolatedItems: [MTVMediaItem]
            if let resolvedId {
                var seenIds: Set<String> = []
                isolatedItems = items.filter { item in
                    item.sourceId == resolvedId && seenIds.insert(item.id).inserted
                }
            } else {
                isolatedItems = []
            }

            let artists = buildArtistSummaries(from: isolatedItems, sourceOrder: activeSources.map(\.id))
            return MTVCatalogAggregationResult(
                mode: .singleSource(sourceId: resolvedId),
                allSources: sources,
                activeSources: activeSources,
                selectedSingleSourceId: resolvedId,
                items: isolatedItems,
                artists: artists,
                sourceErrors: sourceErrors
            )
        }
    }

    /// Convenience overload reading aggregation flags from `MTVModuleSettingsSnapshot`.
    public static func aggregate(
        sources: [MTVSourceDescriptor],
        items: [MTVMediaItem],
        settings: MTVModuleSettingsSnapshot,
        priorityOrder: [MTVSourceKind] = defaultSourcePriorityOrder,
        sourceErrors: [String: String] = [:]
    ) -> MTVCatalogAggregationResult {
        aggregate(
            sources: sources,
            items: items,
            aggregateServers: settings.aggregateServers,
            disabledSourceIds: settings.disabledSourceIds,
            selectedSingleSourceId: settings.selectedSingleSourceId,
            priorityOrder: priorityOrder,
            sourceErrors: sourceErrors
        )
    }

    /// Deduplicates items by `dedupKey`, retaining the highest-scoring candidate
    /// (combining source priority and metadata richness).
    public static func deduplicateItems(
        _ items: [MTVMediaItem],
        priorityOrder: [MTVSourceKind] = defaultSourcePriorityOrder
    ) -> [MTVMediaItem] {
        var winnerByKey: [String: MTVMediaItem] = [:]
        var keyOrder: [String] = []
        keyOrder.reserveCapacity(items.count)

        for item in items {
            let key = item.dedupKey.isEmpty ? item.id : item.dedupKey
            if let existing = winnerByKey[key] {
                if isPreferredCandidate(item, over: existing, priorityOrder: priorityOrder) {
                    winnerByKey[key] = item
                }
            } else {
                winnerByKey[key] = item
                keyOrder.append(key)
            }
        }

        return keyOrder.compactMap { winnerByKey[$0] }
    }

    /// Aggregates cross-server `MTVArtistSummary` records from an item list.
    public static func buildArtistSummaries(
        from items: [MTVMediaItem],
        sourceOrder: [String] = []
    ) -> [MTVArtistSummary] {
        struct ArtistAccumulator {
            var nameCounts: [String: Int] = [:]
            var firstSeenName: String = ""
            var bestAvatarURL: String?
            var bestAvatarScore: Int = -1
            var itemCount: Int = 0
            var concertCount: Int = 0
            var musicVideoCount: Int = 0
            var audioTrackCount: Int = 0
            var sourceIds: Set<String> = []
        }

        var buckets: [String: ArtistAccumulator] = [:]

        for item in items {
            let trimmedArtist = item.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedArtist.isEmpty else { continue }
            let normalized = MTVMediaItem.normalizeToken(trimmedArtist)
            let key = normalized.isEmpty ? trimmedArtist.lowercased() : normalized

            var acc = buckets[key] ?? ArtistAccumulator()
            if acc.firstSeenName.isEmpty {
                acc.firstSeenName = trimmedArtist
            }
            acc.nameCounts[trimmedArtist, default: 0] += 1
            acc.itemCount += 1
            switch item.contentKind {
            case .concert: acc.concertCount += 1
            case .musicVideo: acc.musicVideoCount += 1
            case .audioTrack: acc.audioTrackCount += 1
            }
            acc.sourceIds.insert(item.sourceId)

            if let artwork = item.artworkURL?.trimmingCharacters(in: .whitespacesAndNewlines), !artwork.isEmpty {
                let candidateScore = metadataRichnessScore(for: item) + (item.contentKind == .concert ? 10 : 0)
                if candidateScore > acc.bestAvatarScore {
                    acc.bestAvatarScore = candidateScore
                    acc.bestAvatarURL = artwork
                }
            }
            buckets[key] = acc
        }

        let sourceRankMap: [String: Int] = Dictionary(
            uniqueKeysWithValues: sourceOrder.enumerated().map { ($0.element, $0.offset) }
        )

        var summaries: [MTVArtistSummary] = []
        summaries.reserveCapacity(buckets.count)

        for (normKey, acc) in buckets {
            let canonicalName = acc.nameCounts.max { lhs, rhs in
                if lhs.value != rhs.value {
                    return lhs.value < rhs.value
                }
                if lhs.key.count != rhs.key.count {
                    return lhs.key.count < rhs.key.count
                }
                return lhs.key > rhs.key
            }?.key ?? acc.firstSeenName

            let orderedSourceIds = acc.sourceIds.sorted { lhs, rhs in
                let lhsRank = sourceRankMap[lhs] ?? Int.max
                let rhsRank = sourceRankMap[rhs] ?? Int.max
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                return lhs < rhs
            }

            summaries.append(
                MTVArtistSummary(
                    id: normKey,
                    name: canonicalName,
                    normalizedName: normKey,
                    avatarURL: acc.bestAvatarURL,
                    itemCount: acc.itemCount,
                    concertCount: acc.concertCount,
                    musicVideoCount: acc.musicVideoCount,
                    audioTrackCount: acc.audioTrackCount,
                    sourceIds: orderedSourceIds
                )
            )
        }

        summaries.sort { lhs, rhs in
            if lhs.itemCount != rhs.itemCount {
                return lhs.itemCount > rhs.itemCount
            }
            if lhs.concertCount != rhs.concertCount {
                return lhs.concertCount > rhs.concertCount
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return summaries
    }

    /// Filters items by optional content kind, artist normalized name, search query, and source ID.
    public static func filterItems(
        _ items: [MTVMediaItem],
        contentKind: MTVContentKind? = nil,
        artistNormalizedName: String? = nil,
        searchQuery: String? = nil,
        sourceId: String? = nil
    ) -> [MTVMediaItem] {
        let targetArtistNorm: String? = {
            guard let raw = artistNormalizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            let norm = MTVMediaItem.normalizeToken(raw)
            return norm.isEmpty ? raw.lowercased() : norm
        }()

        let queryTokens: [String] = {
            guard let raw = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return []
            }
            return raw
                .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
        }()

        let targetSourceId = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines)

        return items.filter { item in
            if let contentKind, item.contentKind != contentKind {
                return false
            }
            if let targetSourceId, !targetSourceId.isEmpty, item.sourceId != targetSourceId {
                return false
            }
            if let targetArtistNorm {
                let itemNorm = MTVMediaItem.normalizeToken(item.artist)
                let effectiveItemNorm = itemNorm.isEmpty ? item.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : itemNorm
                if effectiveItemNorm != targetArtistNorm {
                    return false
                }
            }
            if !queryTokens.isEmpty {
                let haystack = searchableText(for: item)
                for token in queryTokens where !haystack.contains(token) {
                    return false
                }
            }
            return true
        }
    }

    /// Convenience overload accepting `MTVCatalogFilter`.
    public static func filterItems(_ items: [MTVMediaItem], filter: MTVCatalogFilter) -> [MTVMediaItem] {
        filterItems(
            items,
            contentKind: filter.contentKind,
            artistNormalizedName: filter.artistNormalizedName,
            searchQuery: filter.searchQuery,
            sourceId: filter.sourceId
        )
    }

    /// Picks a random item for random roam mode, avoiding `excludingId` whenever another item exists.
    public static func pickRandomItem(
        from items: [MTVMediaItem],
        excludingId: String? = nil,
        fallbackToExcluded: Bool = true
    ) -> MTVMediaItem? {
        var rng = SystemRandomNumberGenerator()
        return pickRandomItem(
            from: items,
            excludingId: excludingId,
            fallbackToExcluded: fallbackToExcluded,
            using: &rng
        )
    }

    /// Deterministic random roam helper accepting an injectable `RandomNumberGenerator`.
    public static func pickRandomItem<G: RandomNumberGenerator>(
        from items: [MTVMediaItem],
        excludingId: String? = nil,
        fallbackToExcluded: Bool = true,
        using generator: inout G
    ) -> MTVMediaItem? {
        guard !items.isEmpty else { return nil }
        let candidates: [MTVMediaItem]
        if let excludingId, !excludingId.isEmpty {
            let filtered = items.filter { $0.id != excludingId }
            if !filtered.isEmpty {
                candidates = filtered
            } else {
                return fallbackToExcluded ? items.first : nil
            }
        } else {
            candidates = items
        }
        return candidates.randomElement(using: &generator)
    }

    // MARK: - Async Multi-Provider Catalog Fetch

    /// Discovers sources from all registered providers concurrently.
    public static func discoverAllSources(
        host: MTVHostContextSnapshot,
        registry: DonbyMTVSourceRegistry = .shared
    ) async -> [MTVSourceDescriptor] {
        let providers = registry.allProviders()
        guard !providers.isEmpty else { return [] }

        var byKind: [MTVSourceKind: [MTVSourceDescriptor]] = [:]
        await withTaskGroup(of: (MTVSourceKind, [MTVSourceDescriptor]).self) { group in
            for provider in providers {
                group.addTask {
                    let discovered = await provider.discoverSources(host: host)
                    return (provider.sourceKind, discovered)
                }
            }
            for await (kind, list) in group {
                byKind[kind] = list
            }
        }

        var ordered: [MTVSourceDescriptor] = []
        var seenIds: Set<String> = []
        for kind in MTVSourceKind.allCases {
            for source in byKind[kind] ?? [] where seenIds.insert(source.id).inserted {
                ordered.append(source)
            }
        }
        return ordered
    }

    /// End-to-end catalog fetch across registered providers respecting `MTVModuleSettingsSnapshot`.
    /// Individual source failures are recorded in `sourceErrors` without failing the whole catalog.
    public static func fetchCatalog(
        host: MTVHostContextSnapshot,
        settings: MTVModuleSettingsSnapshot,
        registry: DonbyMTVSourceRegistry = .shared,
        priorityOrder: [MTVSourceKind] = defaultSourcePriorityOrder
    ) async -> MTVCatalogAggregationResult {
        let allSources = await discoverAllSources(host: host, registry: registry)
        let targetSources: [MTVSourceDescriptor]

        if settings.aggregateServers {
            targetSources = allSources.filter { $0.isAvailable && !settings.disabledSourceIds.contains($0.id) }
        } else if let resolvedId = resolveSingleSourceId(
            selectedSingleSourceId: settings.selectedSingleSourceId,
            sources: allSources,
            disabledSourceIds: settings.disabledSourceIds
        ) {
            targetSources = allSources.filter { $0.id == resolvedId }
        } else {
            targetSources = []
        }

        var fetchedBySourceId: [String: [MTVMediaItem]] = [:]
        var errorsBySourceId: [String: String] = [:]

        await withTaskGroup(of: (String, [MTVMediaItem], String?).self) { group in
            for source in targetSources {
                guard let provider = registry.provider(for: source.kind) else { continue }
                let selectedPartitions = selectedPartitionsForSource(source, settings: settings)
                group.addTask {
                    do {
                        let items = try await provider.fetchItems(
                            for: source,
                            selectedPartitionIds: selectedPartitions,
                            host: host
                        )
                        return (source.id, items, nil)
                    } catch {
                        return (source.id, [], error.localizedDescription)
                    }
                }
            }
            for await (sourceId, items, err) in group {
                fetchedBySourceId[sourceId] = items
                if let err {
                    errorsBySourceId[sourceId] = err
                }
            }
        }

        var mergedItems: [MTVMediaItem] = []
        for source in targetSources {
            if let sourceItems = fetchedBySourceId[source.id] {
                mergedItems.append(contentsOf: sourceItems)
            }
        }

        return aggregate(
            sources: allSources,
            items: mergedItems,
            settings: settings,
            priorityOrder: priorityOrder,
            sourceErrors: errorsBySourceId
        )
    }

    // MARK: - Private Helpers

    private static func selectedPartitionsForSource(
        _ source: MTVSourceDescriptor,
        settings: MTVModuleSettingsSnapshot
    ) -> Set<String>? {
        switch source.kind {
        case .uhd:
            if let bySourceId = settings.uhdCustomPartitions[source.id], !bySourceId.isEmpty {
                return Set(bySourceId)
            }
            if let serverKey = source.serverId?.uuidString,
               let byServerId = settings.uhdCustomPartitions[serverKey],
               !byServerId.isEmpty {
                return Set(byServerId)
            }
            return nil
        case .local:
            return settings.localMusicFolders.isEmpty ? nil : Set(settings.localMusicFolders)
        default:
            return nil
        }
    }

    private static func isPreferredCandidate(
        _ candidate: MTVMediaItem,
        over existing: MTVMediaItem,
        priorityOrder: [MTVSourceKind]
    ) -> Bool {
        let candPriority = sourcePriorityScore(for: candidate.sourceKind, priorityOrder: priorityOrder)
        let existPriority = sourcePriorityScore(for: existing.sourceKind, priorityOrder: priorityOrder)
        let candRichness = metadataRichnessScore(for: candidate)
        let existRichness = metadataRichnessScore(for: existing)

        let candTotal = candPriority + candRichness
        let existTotal = existPriority + existRichness
        if candTotal != existTotal {
            return candTotal > existTotal
        }
        if candPriority != existPriority {
            return candPriority > existPriority
        }
        if candRichness != existRichness {
            return candRichness > existRichness
        }
        if let candDate = candidate.addedAt, let existDate = existing.addedAt, candDate != existDate {
            return candDate > existDate
        }
        return candidate.id < existing.id
    }

    private static func searchableText(for item: MTVMediaItem) -> String {
        var parts: [String] = [
            item.title,
            item.artist,
            item.album ?? "",
            item.sourceName,
            item.qualityBadge ?? "",
            item.codecBadge ?? ""
        ]
        if let year = item.year {
            parts.append(String(year))
        }
        for chapter in item.chapters {
            parts.append(chapter.title)
            if let chapterArtist = chapter.artist {
                parts.append(chapterArtist)
            }
        }
        return parts
            .joined(separator: " ")
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }
}
