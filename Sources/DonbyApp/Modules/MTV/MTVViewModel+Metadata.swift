import SwiftUI
import DonbyCore
import DonbyMTVModule

public enum MTVLibrarySection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case stage = "stage"
    case artists = "artists"
    case unmatched = "unmatched"

    public var id: String { rawValue }
}

public enum MTVSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
    case defaultOrder = "default"
    case artist = "artist"
    case yearDesc = "yearDesc"
    case durationDesc = "durationDesc"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .defaultOrder: return L10n.t("mtv.sort.default", "默认排序")
        case .artist: return L10n.t("mtv.sort.artist", "按艺人")
        case .yearDesc: return L10n.t("mtv.sort.year", "按年份")
        case .durationDesc: return L10n.t("mtv.sort.duration", "按时长")
        }
    }
}

@MainActor
extension MTVViewModel {
    public var unmatchedItems: [MTVMediaItem] {
        items.filter { $0.artistConfidence == .unmatched || $0.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public var resolvedItemsCount: Int {
        items.count - unmatchedItems.count
    }

    /// Re-applies local overrides, alias graph, and enrichment cache to current raw items.
    public func applyMetadataResolution(to rawItems: [MTVMediaItem]) -> [MTVMediaItem] {
        let overrides = MTVMetadataOverrideStore.shared.allOverrides()
        let aliases = MTVMetadataOverrideStore.shared.artistAliases()
        let cache = MTVMetadataCacheStore.shared

        return rawItems.map { raw in
            let ov = overrides[raw.id]
            let cached = cache.metadata(for: raw.id)
            let preliminaryArtist = ov?.artist ?? cached?.artist ?? raw.artist
            let avatarFromCache = preliminaryArtist.isEmpty ? nil : cache.artistAvatar(for: preliminaryArtist)
            return MTVArtistResolver.resolveItem(
                raw,
                override: ov,
                cached: cached,
                cachedArtistAvatar: avatarFromCache,
                userAliases: aliases
            )
        }
    }

    public func triggerBackgroundEnrichment(hostSnapshot: MTVHostContextSnapshot, maxItems: Int = 40) {
        let snapshotItems = items
        let needsWork = snapshotItems.contains {
            $0.artistConfidence != .userManual && ($0.artistConfidence == .unmatched || $0.artist.isEmpty || $0.artistAvatarURL == nil)
        }
        guard needsWork else { return }

        enrichmentTask?.cancel()
        isEnrichingMetadata = true
        enrichmentTask = Task { [weak self] in
            let enriched = await MTVMetadataEnricher.shared.enrichItems(
                snapshotItems,
                host: hostSnapshot,
                maxItems: maxItems
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.isEnrichingMetadata = false
                if !enriched.isEmpty {
                    self.recomputeResolvedCatalog()
                }
            }
        }
    }

    public func triggerManualEnrichment(appState: AppState) {
        let host = Self.makeHostSnapshot(from: appState)
        triggerBackgroundEnrichment(hostSnapshot: host, maxItems: 100)
    }

    public func saveMetadataOverride(
        for item: MTVMediaItem,
        title: String,
        artist: String,
        album: String,
        yearText: String,
        contentKind: MTVContentKind
    ) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedYear = Int(yearText.trimmingCharacters(in: .whitespacesAndNewlines))

        let override = MTVItemMetadataOverride(
            itemId: item.id,
            title: cleanTitle.isEmpty ? item.title : cleanTitle,
            artist: cleanArtist,
            album: cleanAlbum.isEmpty ? nil : cleanAlbum,
            year: parsedYear,
            contentKind: contentKind
        )
        MTVMetadataOverrideStore.shared.setOverride(override)
        recomputeResolvedCatalog()
    }

    public func clearMetadataOverride(for item: MTVMediaItem) {
        MTVMetadataOverrideStore.shared.removeOverride(for: item.id)
        recomputeResolvedCatalog()
    }

    public func mergeArtistAlias(from aliasName: String, to canonicalName: String) {
        MTVMetadataOverrideStore.shared.setArtistAlias(from: aliasName, to: canonicalName)
        recomputeResolvedCatalog()
    }

    public func sortedFilteredItems(_ list: [MTVMediaItem]) -> [MTVMediaItem] {
        switch sortOption {
        case .defaultOrder:
            return list
        case .artist:
            return list.sorted { lhs, rhs in
                let la = lhs.artist.isEmpty ? "\u{FFFF}" : lhs.artist
                let ra = rhs.artist.isEmpty ? "\u{FFFF}" : rhs.artist
                if la != ra { return la.localizedCaseInsensitiveCompare(ra) == .orderedAscending }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        case .yearDesc:
            return list.sorted { ($0.year ?? 0) > ($1.year ?? 0) }
        case .durationDesc:
            return list.sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
        }
    }
}
