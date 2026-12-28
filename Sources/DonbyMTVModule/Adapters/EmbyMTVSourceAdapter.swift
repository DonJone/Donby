import Foundation
import DonbyCore
import DonbyNetwork

/// Host-source adapter for standard Emby and Jellyfin servers.
/// Auto-discovers music video, music, and concert/live libraries and classifies items into
/// `.concert`, `.musicVideo`, or `.audioTrack`.
public struct EmbyMTVSourceAdapter: DonbyMTVSourceCatalogProvider {
    public let sourceKind: MTVSourceKind = .emby

    public static let sourceIdPrefix = "emby:"

    private static let concertKeywords: [String] = [
        "concert", "live", "tour", "unplugged", "festival", "recital",
        "演唱会", "现场", "巡演", "歌会", "音乐会", "livehouse"
    ]

    private static let musicLibraryKeywords: [String] = [
        "concert", "live", "mv", "musicvideo", "music video", "music",
        "演唱会", "现场", "音乐", "音乐视频", "歌会", "巡演"
    ]

    public init() {}

    public static func makeSourceId(for serverId: UUID) -> String {
        "\(sourceIdPrefix)\(serverId.uuidString)"
    }

    public static func parseServerId(from sourceId: String) -> UUID? {
        guard sourceId.hasPrefix(sourceIdPrefix) else { return nil }
        return UUID(uuidString: String(sourceId.dropFirst(sourceIdPrefix.count)))
    }

    public static func isAutoMatchedConcertLibrary(collectionType: String?, name: String) -> Bool {
        let lowerType = (collectionType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerType == "musicvideos" || lowerType == "music" {
            return true
        }
        let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerName.isEmpty else { return false }
        return musicLibraryKeywords.contains { lowerName.contains($0) }
    }

    public static func classifyContentKind(
        itemType: String?,
        collectionType: String?,
        libraryName: String,
        itemTitle: String,
        durationSeconds: Double?
    ) -> MTVContentKind {
        let lowerItemType = (itemType ?? "").lowercased()
        if lowerItemType == "audio" || lowerItemType == "musicalbum" {
            return .audioTrack
        }

        let lowerCollection = (collectionType ?? "").lowercased()
        if lowerCollection == "music" && lowerItemType != "musicvideo" && lowerItemType != "video" && lowerItemType != "movie" {
            return .audioTrack
        }

        let combined = "\(libraryName) \(itemTitle)".lowercased()
        let hasConcertKeyword = concertKeywords.contains { combined.contains($0) }
        if hasConcertKeyword {
            return .concert
        }

        if let durationSeconds, durationSeconds >= 1_200 {
            return .concert
        }

        if lowerItemType == "musicvideo" || lowerCollection == "musicvideos" {
            return .musicVideo
        }

        return lowerItemType == "movie" ? .concert : .musicVideo
    }

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        host.servers.compactMap { server in
            guard server.type != .uhdNative else { return nil }
            let trimmedHost = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedToken = server.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty, !trimmedToken.isEmpty else { return nil }

            let displayName = server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? trimmedHost
                : server.name
            let subtitle = server.type == .jellyfin ? "Jellyfin" : "Emby"

            return MTVSourceDescriptor(
                id: Self.makeSourceId(for: server.id),
                kind: .emby,
                displayName: displayName,
                subtitle: subtitle,
                serverId: server.id,
                isAvailable: true
            )
        }
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        guard let server = resolveServer(for: source, in: host) else { return [] }
        do {
            let views = try await EmbyClient.shared.fetchViews(server: server)
            return views.map { view in
                let matched = Self.isAutoMatchedConcertLibrary(
                    collectionType: view.collectionType,
                    name: view.name
                )
                return MTVLibraryPartitionOption(
                    id: view.id,
                    sourceId: source.id,
                    title: view.name,
                    subtitle: view.collectionType,
                    isAutoMatchedConcert: matched
                )
            }
        } catch {
            DonbyLogger.shared.log(
                "EmbyMTVSourceAdapter fetchViews failed for \(server.name): \(error.localizedDescription)",
                level: .warning,
                subsystem: "MTV"
            )
            return []
        }
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        guard let server = resolveServer(for: source, in: host) else { return [] }

        let allViews = (try? await EmbyClient.shared.fetchViews(server: server)) ?? []
        var viewById: [String: EmbyItem] = [:]
        var matchedIds = Set<String>()
        var autoIds: [String] = []

        for view in allViews {
            if viewById[view.id] == nil {
                viewById[view.id] = view
            }
            if Self.isAutoMatchedConcertLibrary(
                collectionType: view.collectionType,
                name: view.name
            ), matchedIds.insert(view.id).inserted {
                viewById[view.id] = view
                autoIds.append(view.id)
            }
        }

        let targetIds: [String]
        if let selectedPartitionIds, !selectedPartitionIds.isEmpty {
            targetIds = selectedPartitionIds.sorted()
        } else {
            targetIds = autoIds
        }

        guard !targetIds.isEmpty else { return [] }

        var collected: [MTVMediaItem] = []
        var seenIds = Set<String>()

        for parentId in targetIds {
            let view = viewById[parentId]
            let libName = view?.name ?? ""
            let libType = view?.collectionType

            let response = try await EmbyClient.shared.fetchItems(
                server: server,
                parentId: parentId,
                includeItemTypes: "MusicVideo,Audio,Video,Movie",
                sortBy: "DateCreated,SortName",
                sortOrder: "Descending",
                startIndex: 0,
                limit: 200,
                recursive: true
            )

            for embyItem in response.items {
                guard seenIds.insert(embyItem.id).inserted else { continue }
                let mapped = mapEmbyItem(
                    embyItem,
                    server: server,
                    source: source,
                    libraryName: libName,
                    libraryCollectionType: libType
                )
                collected.append(mapped)
            }
        }

        return collected
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard let serverId = item.playbackHint.embyServerId ?? Self.parseServerId(from: item.sourceId),
              let server = host.servers.first(where: { $0.id == serverId && $0.type != .uhdNative }) else {
            return nil
        }
        let rawItemId = item.playbackHint.embyItemId ?? stripItemIdPrefix(item.id)
        let proxyItem = EmbyItem(
            id: rawItemId,
            name: item.title,
            type: item.contentKind == .audioTrack ? "Audio" : "Video"
        )
        return try await EmbyClient.shared.resolvePlaybackResource(server: server, item: proxyItem)
    }

    private func mapEmbyItem(
        _ item: EmbyItem,
        server: EmbyServerConfig,
        source: MTVSourceDescriptor,
        libraryName: String,
        libraryCollectionType: String?
    ) -> MTVMediaItem {
        let duration: Double? = item.durationSeconds > 0 ? item.durationSeconds : nil
        let kind = Self.classifyContentKind(
            itemType: item.type,
            collectionType: libraryCollectionType,
            libraryName: libraryName,
            itemTitle: item.name,
            durationSeconds: duration
        )

        let inferredArtist = inferArtist(from: item)
        let parsed = MTVArtistResolver.extractArtist(
            fromTitle: item.name,
            originalTitle: item.originalTitle,
            blockedSourceNames: [source.displayName, libraryName]
        )
        let finalArtist: String
        let confidence: MTVArtistConfidence
        if let verified = inferredArtist {
            finalArtist = MTVArtistResolver.canonicalizeArtistName(verified)
            confidence = .verifiedCredits
        } else if let extracted = parsed.artist {
            finalArtist = extracted
            confidence = .titleParsed
        } else {
            finalArtist = ""
            confidence = .unmatched
        }
        let parsedTitle = inferredArtist == nil ? parsed.cleanedTitle : item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let artworkURL = EmbyClient.shared.imageURL(server: server, item: item, kind: .primary, maxWidth: 600)?.absoluteString
        let backdropURL = EmbyClient.shared.imageURL(server: server, item: item, kind: .backdrop, maxWidth: 1280)?.absoluteString
        let chapters: [MTVChapterTrack] = (item.chapters ?? []).enumerated().map { idx, ch in
            MTVChapterTrack(
                index: idx,
                title: (ch.name?.isEmpty == false ? ch.name! : "Chapter \(idx + 1)"),
                startSeconds: ch.startSeconds
            )
        }
        let codec = item.primaryVideoStream?.codec?.uppercased() ?? item.audioStreams.first?.codec?.uppercased()
        let addedDate = parseISO8601(item.dateCreated)

        return MTVMediaItem(
            id: "\(source.id):\(item.id)",
            sourceId: source.id,
            sourceKind: .emby,
            sourceName: source.displayName,
            contentKind: kind,
            title: parsedTitle,
            originalTitle: item.originalTitle,
            artist: finalArtist,
            artistConfidence: confidence,
            album: item.seriesName ?? (libraryName.isEmpty ? nil : libraryName),
            year: item.productionYear,
            durationSeconds: duration,
            artworkURL: artworkURL,
            backdropURL: backdropURL,
            overview: item.overview,
            qualityBadge: item.resolutionBadge,
            codecBadge: codec,
            chapters: chapters,
            playbackHint: MTVPlaybackHint(
                isAudioOnly: kind == .audioTrack,
                isBlurayISO: item.container?.lowercased() == "iso",
                embyServerId: server.id,
                embyItemId: item.id
            ),
            addedAt: addedDate
        )
    }

    private func inferArtist(from item: EmbyItem) -> String? {
        if let firstPerson = item.people?.first(where: {
            let t = ($0.type ?? "").lowercased()
            return t.isEmpty || t == "actor" || t == "artist" || t == "composer"
        })?.name, let valid = MTVArtistResolver.sanitizeCandidate(firstPerson) {
            return valid
        }
        if let series = item.seriesName, let valid = MTVArtistResolver.sanitizeCandidate(series) {
            return valid
        }
        return nil
    }

    private func resolveServer(
        for source: MTVSourceDescriptor,
        in host: MTVHostContextSnapshot
    ) -> EmbyServerConfig? {
        guard let serverId = source.serverId ?? Self.parseServerId(from: source.id) else {
            return nil
        }
        return host.servers.first { $0.id == serverId && $0.type != .uhdNative }
    }

    private func stripItemIdPrefix(_ itemId: String) -> String {
        guard let idx = itemId.lastIndex(of: ":") else { return itemId }
        return String(itemId[itemId.index(after: idx)...])
    }

    private func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: raw) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
