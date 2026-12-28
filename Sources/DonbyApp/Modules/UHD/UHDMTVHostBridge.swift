#if canImport(DonbyUHDModule)
import Foundation
import DonbyCore
import DonbyNetwork
import DonbyUHDModule

/// Runtime bridge connecting `DonbyUHDModule` to `DonbyMTVSourceRegistry`
/// so `DonbyMTVModule` can discover and play UHDNow concert/music partitions
/// without ever importing `DonbyUHDModule`.
public final class UHDMTVHostBridge: DonbyMTVUHDHostBridge, @unchecked Sendable {
    public static let shared = UHDMTVHostBridge()

    private static let concertKeywords: [String] = [
        "concert", "live", "music", "musicvideo", "mv", "tour", "recital",
        "演唱会", "现场", "音乐", "歌会", "音乐会", "巡演"
    ]

    private init() {}

    public static func registerIfNeeded() {
        DonbyMTVSourceRegistry.shared.registerUHDBridge(shared)
    }

    public static func isAutoMatchedConcertPartition(title: String) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return concertKeywords.contains { lower.contains($0) }
    }

    public func fetchPartitions(server: EmbyServerConfig) async -> [MTVLibraryPartitionOption] {
        guard server.type == .uhdNative,
              !server.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        let sourceId = "uhd:\(server.id.uuidString)"
        do {
            let collections = try await UHDStreamClient.shared.fetchCollections(server: server, mode: .normal)
            return collections.map { col in
                let subtitle = col.childCount.map { L10n.f("mtv.source.partition.count", "%@ 项", String(describing: $0)) }
                return MTVLibraryPartitionOption(
                    id: col.id,
                    sourceId: sourceId,
                    title: col.name,
                    subtitle: subtitle,
                    isAutoMatchedConcert: Self.isAutoMatchedConcertPartition(title: col.name)
                )
            }
        } catch {
            DonbyLogger.shared.log(
                "UHDMTVHostBridge fetchPartitions failed for \(server.name): \(error.localizedDescription)",
                level: .warning,
                subsystem: "MTV"
            )
            return []
        }
    }

    public func fetchItems(
        server: EmbyServerConfig,
        partitionIds: Set<String>
    ) async throws -> [MTVMediaItem] {
        guard server.type == .uhdNative, !partitionIds.isEmpty else {
            return []
        }

        let sourceId = "uhd:\(server.id.uuidString)"
        let sourceName = server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "UHDNow"
            : server.name

        var collected: [MTVMediaItem] = []
        var seenIds = Set<String>()

        for partitionId in partitionIds.sorted() {
            let page = try await UHDStreamClient.shared.fetchCollectionItems(
                server: server,
                collectionId: partitionId,
                limit: 100
            )
            for item in page.items {
                guard seenIds.insert(item.id).inserted else { continue }
                collected.append(
                    mapUHDItem(
                        item,
                        server: server,
                        sourceId: sourceId,
                        sourceName: sourceName
                    )
                )
            }
        }

        return collected
    }

    public func resolvePlayback(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async throws -> ResolvedPlaybackResource? {
        guard server.type == .uhdNative else { return nil }
        let rawItemId = item.playbackHint.embyItemId ?? stripItemIdPrefix(item.id)
        let proxy = EmbyItem(
            id: rawItemId,
            name: item.title,
            type: "Movie",
            uhdMediaType: "movie"
        )
        return try await UHDStreamClient.shared.resolvePlaybackResource(server: server, item: proxy)
    }

    public func enrichItemMetadata(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async -> MTVEnrichedMetadata? {
        guard server.type == .uhdNative else { return nil }
        let rawItemId = item.playbackHint.embyItemId ?? stripItemIdPrefix(item.id)
        guard !rawItemId.isEmpty else { return nil }

        var bestArtist: String?
        var bestAvatar: String?
        var resolvedOriginalTitle: String? = item.originalTitle

        if let credits = try? await UHDStreamClient.shared.fetchCredits(server: server, mediaId: rawItemId, limit: 12),
           !credits.isEmpty {
            let performers = credits.filter { person in
                let typeLower = (person.type ?? "").lowercased()
                let roleLower = (person.role ?? "").lowercased()
                if typeLower == "director" || typeLower == "writer" || typeLower == "producer" {
                    return false
                }
                return typeLower.isEmpty || typeLower == "actor" || typeLower == "cast" || roleLower.contains("self")
            }
            let primary = performers.first(where: { $0.uhdImageURL != nil }) ?? performers.first ?? credits.first
            if let primary {
                let cleanedName = primary.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanedName.isEmpty {
                    bestArtist = cleanedName
                }
                if let url = primary.uhdImageURL, !url.isEmpty {
                    bestAvatar = url
                }
            }
        }

        if resolvedOriginalTitle == nil {
            let stub = EmbyItem(id: rawItemId, name: item.title, type: "Movie", uhdMediaType: "movie")
            if let detail = try? await UHDStreamClient.shared.fetchItemDetail(server: server, item: stub) {
                if let orig = detail.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !orig.isEmpty {
                    resolvedOriginalTitle = orig
                }
            }
        }

        guard bestArtist != nil || bestAvatar != nil || resolvedOriginalTitle != nil else {
            return nil
        }
        return MTVEnrichedMetadata(
            artist: bestArtist,
            artistAvatarURL: bestAvatar,
            originalTitle: resolvedOriginalTitle,
            confidence: bestArtist != nil ? .verifiedCredits : .unmatched,
            sourceLabel: "UHD Credits"
        )
    }

    private func mapUHDItem(
        _ item: EmbyItem,
        server: EmbyServerConfig,
        sourceId: String,
        sourceName: String
    ) -> MTVMediaItem {
        let duration: Double? = item.durationSeconds > 0 ? item.durationSeconds : nil
        let isMV = (item.name.lowercased().contains(" mv") || item.name.lowercased().hasSuffix("mv"))
            && (duration ?? 3600) < 900

        // Prefer structured cast/performer if present on summary; NEVER fall back to server name ("UHDNow").
        let structuredPerformer = item.people?.first(where: {
            let t = ($0.type ?? "").lowercased()
            return t.isEmpty || t == "actor" || t == "cast"
        })
        let initialArtist = structuredPerformer?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let initialConfidence: MTVArtistConfidence = initialArtist.isEmpty ? .unmatched : .verifiedCredits

        return MTVMediaItem(
            id: "\(sourceId):\(item.id)",
            sourceId: sourceId,
            sourceKind: .uhd,
            sourceName: sourceName,
            contentKind: isMV ? .musicVideo : .concert,
            title: item.name.trimmingCharacters(in: .whitespacesAndNewlines),
            originalTitle: item.originalTitle,
            artist: initialArtist,
            artistAvatarURL: structuredPerformer?.uhdImageURL,
            artistConfidence: initialConfidence,
            year: item.productionYear,
            durationSeconds: duration,
            artworkURL: item.uhdPosterURL ?? item.uhdThumbURL,
            backdropURL: item.uhdBackdropURL,
            overview: item.overview,
            qualityBadge: item.resolutionBadge,
            codecBadge: item.primaryVideoStream?.codec?.uppercased(),
            playbackHint: MTVPlaybackHint(
                isAudioOnly: false,
                embyServerId: server.id,
                embyItemId: item.id
            )
        )
    }

    private func stripItemIdPrefix(_ itemId: String) -> String {
        guard let idx = itemId.lastIndex(of: ":") else { return itemId }
        return String(itemId[itemId.index(after: idx)...])
    }
}
#endif
