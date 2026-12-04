import Foundation

public enum SeriesCollectionSource: String, Codable, Hashable, Sendable {
    case embyBoxSet
    case tmdbCollection
    case hybrid
}

public struct SeriesCollectionServerMatch: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(serverId.uuidString)|\(item.id)" }
    public let serverId: UUID
    public let serverName: String
    public let item: EmbyItem

    public init(serverId: UUID, serverName: String, item: EmbyItem) {
        self.serverId = serverId
        self.serverName = serverName
        self.item = item
    }
}

public struct SeriesCollectionPart: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let tmdbId: Int?
    public let title: String
    public let originalTitle: String?
    public let overview: String?
    public let releaseDate: String?
    public let releaseYear: Int?
    public let posterURL: String?
    public let backdropURL: String?
    public let voteAverage: Double?
    public let matchedItem: EmbyItem?
    public let matchedServerId: UUID?
    public let matchedServerName: String?
    public let alternateMatches: [SeriesCollectionServerMatch]

    public init(
        id: String, tmdbId: Int? = nil, title: String, originalTitle: String? = nil, overview: String? = nil,
        releaseDate: String? = nil, releaseYear: Int? = nil, posterURL: String? = nil, backdropURL: String? = nil,
        voteAverage: Double? = nil, matchedItem: EmbyItem? = nil, matchedServerId: UUID? = nil,
        matchedServerName: String? = nil, alternateMatches: [SeriesCollectionServerMatch] = []
    ) {
        self.id = id; self.tmdbId = tmdbId; self.title = title; self.originalTitle = originalTitle
        self.overview = overview; self.releaseDate = releaseDate; self.releaseYear = releaseYear
        self.posterURL = posterURL; self.backdropURL = backdropURL; self.voteAverage = voteAverage
        self.matchedItem = matchedItem; self.matchedServerId = matchedServerId
        self.matchedServerName = matchedServerName; self.alternateMatches = alternateMatches
    }

    public var isAvailable: Bool { matchedItem != nil }
    public var isPlayed: Bool { matchedItem?.userData?.played == true }

    public var displayYear: Int? {
        releaseYear
            ?? matchedItem?.productionYear
            ?? SeriesCollectionMatcher.extractYear(from: releaseDate)
            ?? SeriesCollectionMatcher.extractYear(from: matchedItem?.premiereDate)
    }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let matched = matchedItem?.name.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty {
            return matched
        }
        return originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

public struct SeriesCollectionInfo: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let source: SeriesCollectionSource
    public let name: String
    public let originalName: String?
    public let overview: String?
    public let tmdbCollectionId: Int?
    public let boxSetItem: EmbyItem?
    public let primaryServerId: UUID?
    public let posterURL: String?
    public let backdropURL: String?
    public let parts: [SeriesCollectionPart]

    public init(
        id: String, source: SeriesCollectionSource, name: String, originalName: String? = nil,
        overview: String? = nil, tmdbCollectionId: Int? = nil, boxSetItem: EmbyItem? = nil,
        primaryServerId: UUID? = nil, posterURL: String? = nil, backdropURL: String? = nil,
        parts: [SeriesCollectionPart]
    ) {
        self.id = id; self.source = source; self.name = name; self.originalName = originalName
        self.overview = overview; self.tmdbCollectionId = tmdbCollectionId; self.boxSetItem = boxSetItem
        self.primaryServerId = primaryServerId; self.posterURL = posterURL
        self.backdropURL = backdropURL; self.parts = parts
    }

    public var availableCount: Int { parts.filter(\.isAvailable).count }
    public var totalCount: Int { parts.count }
    public var playedCount: Int { parts.filter(\.isPlayed).count }
    public var progressFraction: Double { totalCount > 0 ? Double(playedCount) / Double(totalCount) : 0 }

    public var displayName: String {
        Self.cleanedCollectionName(name)
    }

    public static func cleanedCollectionName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let pattern = #"\s*[（(]\s*系列\s*[）)]"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        let stripped = regex
            .stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? trimmed : stripped
    }

    public var nextPlayablePart: SeriesCollectionPart? {
        parts.first(where: { $0.isAvailable && !$0.isPlayed }) ?? parts.first(where: \.isAvailable)
    }

    public func makeSyntheticBoxSetItem() -> EmbyItem {
        EmbyItem(
            id: id, name: name, originalTitle: originalName, serverId: primaryServerId?.uuidString,
            type: "BoxSet", overview: overview, uhdPosterURL: posterURL, uhdBackdropURL: backdropURL
        )
    }
}

public struct TMDBCollectionPartSnapshot: Codable, Equatable, Sendable {
    public let id: Int
    public let title: String
    public let originalTitle: String?
    public let overview: String?
    public let releaseDate: String?
    public let posterPath: String?
    public let backdropPath: String?
    public let voteAverage: Double?
    public let mediaType: String?

    public init(
        id: Int, title: String, originalTitle: String? = nil, overview: String? = nil,
        releaseDate: String? = nil, posterPath: String? = nil, backdropPath: String? = nil,
        voteAverage: Double? = nil, mediaType: String? = nil
    ) {
        self.id = id; self.title = title; self.originalTitle = originalTitle; self.overview = overview
        self.releaseDate = releaseDate; self.posterPath = posterPath; self.backdropPath = backdropPath
        self.voteAverage = voteAverage; self.mediaType = mediaType
    }

    public var releaseYear: Int? { SeriesCollectionMatcher.extractYear(from: releaseDate) }
}

public struct TMDBCollectionSnapshot: Codable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let originalName: String?
    public let overview: String?
    public let posterPath: String?
    public let backdropPath: String?
    public let parts: [TMDBCollectionPartSnapshot]

    public init(
        id: Int, name: String, originalName: String? = nil, overview: String? = nil,
        posterPath: String? = nil, backdropPath: String? = nil, parts: [TMDBCollectionPartSnapshot]
    ) {
        self.id = id; self.name = name; self.originalName = originalName; self.overview = overview
        self.posterPath = posterPath; self.backdropPath = backdropPath; self.parts = parts
    }
}

public enum TMDBPublicConfig {
    public static let defaultAPIKey = "f6bd687ffa63cd282b6ff2c6877f2669"

    public static var apiKey: String {
        if let override = ProcessInfo.processInfo.environment["DONBY_TMDB_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return defaultAPIKey
    }

    public static func posterURL(path: String?, size: String = "w500") -> String? {
        imageURL(path: path, size: size)
    }

    public static func backdropURL(path: String?, size: String = "w1280") -> String? {
        imageURL(path: path, size: size)
    }

    private static func imageURL(path: String?, size: String) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        let cleanPath = raw.hasPrefix("/") ? raw : "/\(raw)"
        return "https://image.tmdb.org/t/p/\(size)\(cleanPath)"
    }
}

public enum SeriesCollectionMatcher {
    public static func extractYear(from dateString: String?) -> Int? {
        guard let raw = dateString?.trimmingCharacters(in: .whitespacesAndNewlines), raw.count >= 4 else { return nil }
        guard let year = Int(String(raw.prefix(4))), (1880...2100).contains(year) else { return nil }
        return year
    }

    public static func normalizeTitle(_ raw: String) -> String {
        let folded = raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        let scalars = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func sortPartsChronologically(_ parts: [SeriesCollectionPart]) -> [SeriesCollectionPart] {
        parts.sorted { lhs, rhs in
            let lDate = normalizedDateKey(lhs.releaseDate)
            let rDate = normalizedDateKey(rhs.releaseDate)
            switch (lDate, rDate) {
            case let (l?, r?) where l != r:
                return l < r
            case (.some, .none):
                if let rYear = rhs.displayYear, let lYear = lhs.displayYear, lYear != rYear { return lYear < rYear }
                return true
            case (.none, .some):
                if let lYear = lhs.displayYear, let rYear = rhs.displayYear, lYear != rYear { return lYear < rYear }
                return false
            default:
                break
            }

            switch (lhs.displayYear, rhs.displayYear) {
            case let (ly?, ry?) where ly != ry: return ly < ry
            case (.some, .none): return true
            case (.none, .some): return false
            default: break
            }
            return lhs.displayTitle.localizedStandardCompare(rhs.displayTitle) == .orderedAscending
        }
    }

    public static func matchPart(
        tmdbPart: TMDBCollectionPartSnapshot,
        candidatesByServer: [UUID: (serverName: String, items: [EmbyItem])],
        primaryServerId: UUID?
    ) -> (primary: SeriesCollectionServerMatch?, alternates: [SeriesCollectionServerMatch]) {
        let targetTitles = normalizedTitleSet(primary: tmdbPart.title, secondary: tmdbPart.originalTitle)
        let targetYear = tmdbPart.releaseYear

        struct ScoredMatch {
            let match: SeriesCollectionServerMatch
            let isPrimaryServer: Bool
            let isExactTmdb: Bool
        }

        var perServerMatches: [ScoredMatch] = []
        for (serverId, entry) in candidatesByServer {
            let isPrimary = (serverId == primaryServerId)
            if let exact = entry.items.first(where: { $0.tmdbIntId == tmdbPart.id }) {
                perServerMatches.append(ScoredMatch(
                    match: SeriesCollectionServerMatch(serverId: serverId, serverName: entry.serverName, item: exact),
                    isPrimaryServer: isPrimary,
                    isExactTmdb: true
                ))
                continue
            }

            guard !targetTitles.isEmpty else { continue }
            if let fallback = entry.items.first(where: { item in
                if let itemTmdb = item.tmdbIntId, itemTmdb != tmdbPart.id { return false }
                return matchesTitleAndYear(item: item, targetTitles: targetTitles, targetYear: targetYear)
            }) {
                perServerMatches.append(ScoredMatch(
                    match: SeriesCollectionServerMatch(serverId: serverId, serverName: entry.serverName, item: fallback),
                    isPrimaryServer: isPrimary,
                    isExactTmdb: false
                ))
            }
        }

        perServerMatches.sort { lhs, rhs in
            if lhs.isPrimaryServer != rhs.isPrimaryServer { return lhs.isPrimaryServer }
            if lhs.isExactTmdb != rhs.isExactTmdb { return lhs.isExactTmdb }
            let nameOrder = lhs.match.serverName.localizedStandardCompare(rhs.match.serverName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.match.serverId.uuidString < rhs.match.serverId.uuidString
        }

        guard let first = perServerMatches.first else { return (nil, []) }
        return (first.match, perServerMatches.dropFirst().map(\.match))
    }

    public static func mergeCollection(
        tmdb: TMDBCollectionSnapshot?,
        embyBoxSet: EmbyItem?,
        embyBoxSetChildren: [EmbyItem],
        embyServer: EmbyServerConfig?,
        crossServerMatchesByTmdbId: [Int: [SeriesCollectionServerMatch]],
        primaryServerId: UUID?
    ) -> SeriesCollectionInfo {
        let effectivePrimaryServerId = primaryServerId ?? embyServer?.id
        let source: SeriesCollectionSource = (tmdb != nil && embyBoxSet != nil)
            ? .hybrid : (tmdb != nil ? .tmdbCollection : .embyBoxSet)

        var candidatesByServer: [UUID: (serverName: String, items: [EmbyItem])] = [:]
        func appendCandidate(serverId: UUID, serverName: String, item: EmbyItem) {
            var existing = candidatesByServer[serverId] ?? (serverName: serverName, items: [])
            if !existing.items.contains(where: { $0.id == item.id }) { existing.items.append(item) }
            candidatesByServer[serverId] = existing
        }

        if let embyServer {
            let sName = embyServer.cardDisplayTitle
            for child in embyBoxSetChildren {
                appendCandidate(serverId: embyServer.id, serverName: sName, item: child)
            }
        }
        for matches in crossServerMatchesByTmdbId.values {
            for m in matches {
                appendCandidate(serverId: m.serverId, serverName: m.serverName, item: m.item)
            }
        }

        var parts: [SeriesCollectionPart] = []
        var consumedBoxSetItemIds: Set<String> = []
        var consumedTmdbIds: Set<Int> = []
        var consumedTitleYears: [(titles: Set<String>, year: Int?)] = []

        if let tmdb {
            for tmdbPart in tmdb.parts {
                let matched = matchPart(
                    tmdbPart: tmdbPart,
                    candidatesByServer: candidatesByServer,
                    primaryServerId: effectivePrimaryServerId
                )
                consumedTmdbIds.insert(tmdbPart.id)
                let partTitles = normalizedTitleSet(primary: tmdbPart.title, secondary: tmdbPart.originalTitle)
                if !partTitles.isEmpty { consumedTitleYears.append((titles: partTitles, year: tmdbPart.releaseYear)) }
                if let primary = matched.primary, primary.serverId == embyServer?.id {
                    consumedBoxSetItemIds.insert(primary.item.id)
                }
                for alt in matched.alternates where alt.serverId == embyServer?.id {
                    consumedBoxSetItemIds.insert(alt.item.id)
                }

                parts.append(SeriesCollectionPart(
                    id: "tmdb:\(tmdbPart.id)",
                    tmdbId: tmdbPart.id,
                    title: tmdbPart.title,
                    originalTitle: tmdbPart.originalTitle ?? matched.primary?.item.originalTitle,
                    overview: firstNonEmpty(tmdbPart.overview, matched.primary?.item.overview),
                    releaseDate: tmdbPart.releaseDate ?? matched.primary?.item.premiereDate,
                    releaseYear: tmdbPart.releaseYear ?? matched.primary?.item.productionYear,
                    posterURL: TMDBPublicConfig.posterURL(path: tmdbPart.posterPath) ?? matched.primary?.item.uhdPosterURL,
                    backdropURL: TMDBPublicConfig.backdropURL(path: tmdbPart.backdropPath) ?? matched.primary?.item.uhdBackdropURL,
                    voteAverage: tmdbPart.voteAverage ?? matched.primary?.item.communityRating,
                    matchedItem: matched.primary?.item,
                    matchedServerId: matched.primary?.serverId,
                    matchedServerName: matched.primary?.serverName,
                    alternateMatches: matched.alternates
                ))
            }
        }

        let embyServerTag = embyServer?.id.uuidString ?? "local"
        for child in embyBoxSetChildren {
            if consumedBoxSetItemIds.contains(child.id) { continue }
            if let childTmdb = child.tmdbIntId, consumedTmdbIds.contains(childTmdb) { continue }
            if consumedTitleYears.contains(where: { matchesTitleAndYear(item: child, targetTitles: $0.titles, targetYear: $0.year) }) {
                continue
            }

            let childAlts: [SeriesCollectionServerMatch] = child.tmdbIntId.flatMap { crossServerMatchesByTmdbId[$0] }?
                .filter { $0.serverId != embyServer?.id || $0.item.id != child.id } ?? []

            parts.append(SeriesCollectionPart(
                id: "emby:\(embyServerTag):\(child.id)",
                tmdbId: child.tmdbIntId,
                title: child.name,
                originalTitle: child.originalTitle,
                overview: child.overview,
                releaseDate: child.premiereDate,
                releaseYear: child.productionYear ?? extractYear(from: child.premiereDate),
                posterURL: child.uhdPosterURL,
                backdropURL: child.uhdBackdropURL,
                voteAverage: child.communityRating,
                matchedItem: child,
                matchedServerId: embyServer?.id,
                matchedServerName: embyServer?.cardDisplayTitle,
                alternateMatches: childAlts
            ))
        }

        let collectionId: String
        if let tmdb {
            collectionId = "tmdb:\(tmdb.id)"
        } else if let embyBoxSet, let embyServer {
            collectionId = "boxset:\(embyServer.id.uuidString):\(embyBoxSet.id)"
        } else if let embyBoxSet {
            collectionId = "boxset:local:\(embyBoxSet.id)"
        } else {
            collectionId = "collection:empty"
        }

        return SeriesCollectionInfo(
            id: collectionId,
            source: source,
            name: firstNonEmpty(tmdb?.name, embyBoxSet?.name) ?? "",
            originalName: firstNonEmpty(tmdb?.originalName, embyBoxSet?.originalTitle),
            overview: firstNonEmpty(embyBoxSet?.overview, tmdb?.overview),
            tmdbCollectionId: tmdb?.id,
            boxSetItem: embyBoxSet,
            primaryServerId: effectivePrimaryServerId,
            posterURL: TMDBPublicConfig.posterURL(path: tmdb?.posterPath) ?? embyBoxSet?.uhdPosterURL,
            backdropURL: TMDBPublicConfig.backdropURL(path: tmdb?.backdropPath) ?? embyBoxSet?.uhdBackdropURL,
            parts: sortPartsChronologically(parts)
        )
    }

    private static func normalizedDateKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), trimmed.count >= 4 else { return nil }
        if trimmed.count >= 10 {
            let prefix10 = String(trimmed.prefix(10))
            if prefix10[prefix10.index(prefix10.startIndex, offsetBy: 4)] == "-" { return prefix10 }
        }
        return extractYear(from: trimmed).map { String(format: "%04d-99-99", $0) }
    }

    private static func normalizedTitleSet(primary: String, secondary: String?) -> Set<String> {
        var result: Set<String> = []
        let n1 = normalizeTitle(primary)
        if !n1.isEmpty { result.insert(n1) }
        if let secondary {
            let n2 = normalizeTitle(secondary)
            if !n2.isEmpty { result.insert(n2) }
        }
        return result
    }

    private static func matchesTitleAndYear(item: EmbyItem, targetTitles: Set<String>, targetYear: Int?) -> Bool {
        let itemTitles = normalizedTitleSet(primary: item.name, secondary: item.originalTitle)
        guard !itemTitles.isDisjoint(with: targetTitles) else { return false }
        if let targetYear, let itemYear = item.productionYear ?? extractYear(from: item.premiereDate) {
            return abs(itemYear - targetYear) <= 1
        }
        return true
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for v in values {
            if let trimmed = v?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}
