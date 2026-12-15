import SwiftUI
import DonbyCore
import DonbyNetwork

@MainActor
public final class DonbyDownloadStatusStore: ObservableObject {
    @Published public var statusIndex: DonbyDownloadStatusIndex = .empty

    public init() {}
}

@MainActor
public final class DonbySearchStore: ObservableObject {
    @Published public var globalSearchQuery: String = ""
    @Published public var globalSearchRemoteResults: [EmbyItem] = []
    @Published public var globalSearchRemoteResultsByServerId: [UUID: [EmbyItem]] = [:]
    @Published public var globalSearchRemoteScopeKey: String = ""

    public init() {}
}

@MainActor
public final class DonbyRatingsStore: ObservableObject {
    @Published public var multiPlatformRatingsByItemId: [String: MultiPlatformRatings] = [:]

    public init() {}
}

@MainActor
public final class DonbyWatchHistoryStore: ObservableObject {
    @Published public var watchHistory: [WatchRecordItem] = []

    public init() {}
}

extension AppState {
    func performBatchedHomeShelfUpdate(_ body: () -> Void) {
        let wasBatching = isBatchUpdatingHomeShelves
        isBatchUpdatingHomeShelves = true
        do {
            defer { isBatchUpdatingHomeShelves = wasBatching }
            body()
        }
        if !wasBatching && !isLoadingFromDisk && !isSuppressingHomeShelfRefresh && openedServerId != nil {
            refreshCachedHomeShelvesIfNeeded()
        }
    }

    func performWithoutHomeShelfRefresh(_ body: () -> Void) {
        let wasSuppressing = isSuppressingHomeShelfRefresh
        isSuppressingHomeShelfRefresh = true
        defer { isSuppressingHomeShelfRefresh = wasSuppressing }
        body()
    }

    func mergeRatingsBatch(_ updates: [String: MultiPlatformRatings]) {
        guard !updates.isEmpty else { return }
        var merged = ratingsStore.multiPlatformRatingsByItemId
        var didChange = false
        for (itemId, rating) in updates {
            if merged[itemId] != rating {
                merged[itemId] = rating
                didChange = true
            }
        }
        if didChange {
            ratingsStore.multiPlatformRatingsByItemId = merged
        }
    }

    public func openServer(_ server: EmbyServerConfig) {
        cancelPendingPlaybackStart()
        homeCurationGeneration &+= 1
        let isSwitchingServer = (openedServerId != server.id)
        selectedLibrary = nil
        detailStack.removeAll()
        detailOfflineFocusIds.removeAll()
        detailFocusedEpisodeMemory.removeAll()
        detailServerIdBySeriesKey.removeAll()
        homeErrorMessage = nil
        inFlightSeriesNameTasks.removeAll()
        if isSwitchingServer {
            embyInlineSearchQuery = ""
            embyInlineSearchResults = []
            embyInlineSearchTruncated = false
            embyInlineSearchLastServerId = nil
            embyInlineSearchLastFetchedQuery = ""
            librarySearchQueryById.removeAll()
            DonbyAppExtensionCenter.shared.plugin?.resetHomeShelves()
        }

        // Instantaneous switch from in-memory snapshot; fall back to off-main-thread disk decode on miss
        if let snap = ServerHomeCacheStore.shared.cachedSnapshotInMemory(for: server.id), !snap.libraryViews.isEmpty {
            performBatchedHomeShelfUpdate {
                activeServerId = server.id
                openedServerId = server.id
                applyHomeSnapshot(snap, for: server)
            }
            if !ServerHomeCacheStore.shared.isSnapshotFresh(for: server.id) {
                Task { await loadActiveServerHome(syncDomains: true, forceRefresh: false) }
            }
        } else {
            performBatchedHomeShelfUpdate {
                activeServerId = server.id
                openedServerId = server.id
                self.libraryViews = []
                self.resumeItems = []
                self.nextUpItems = []
                self.favoriteItems = []
                self.latestByLibrary = [:]
            }
            self.carouselItems = []
            let hasHost = !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.isLoadingHome = hasHost
            let targetServer = server
            Task { @MainActor [weak self] in
                let snap = await ServerHomeCacheStore.shared.loadSnapshotFromDiskAsync(for: targetServer.id)
                guard let self, self.openedServerId == targetServer.id else { return }
                if let snap, !snap.libraryViews.isEmpty {
                    if self.libraryViews.isEmpty {
                        self.applyHomeSnapshot(snap, for: targetServer)
                    }
                    if !ServerHomeCacheStore.shared.isSnapshotFresh(for: targetServer.id) {
                        Task { await self.loadActiveServerHome(syncDomains: true, forceRefresh: false) }
                    }
                } else if hasHost {
                    Task { await self.loadActiveServerHome(syncDomains: true, forceRefresh: false) }
                }
            }
        }

        PlaybackIntentCoordinator.shared.warmServerOnConnectOrLaunch(server: server)
    }

    func applyHomeSnapshot(_ snap: ServerHomeCacheStore.ServerHomeSnapshot, for server: EmbyServerConfig) {
        homeCurationGeneration &+= 1
        let curationGeneration = homeCurationGeneration
        let targetServerId = server.id

        performBatchedHomeShelfUpdate {
            if self.libraryViews != snap.libraryViews { self.libraryViews = snap.libraryViews }
            if self.resumeItems != snap.resumeItems { self.resumeItems = snap.resumeItems }
            if self.nextUpItems != snap.nextUpItems { self.nextUpItems = snap.nextUpItems }
            if self.favoriteItems != snap.favoriteItems { self.favoriteItems = snap.favoriteItems }
            if self.latestByLibrary != snap.latestByLibrary { self.latestByLibrary = snap.latestByLibrary }
        }
        if self.carouselItems != snap.carouselItems {
            self.carouselItems = snap.carouselItems
        }
        self.isLoadingHome = false

        let explicitAnime = DonbyAppExtensionCenter.shared.plugin?.isAnimeModeActive(for: server)
        let serverName = server.name
        let currentSlot = HomeHeroCurator.rotationSlot()
        let snapSlot = snap.heroRotationSlot ?? HomeHeroCurator.rotationSlot(for: snap.cachedAt)
        let hasCandidates = !snap.latestByLibrary.isEmpty || !(snap.heroCandidatePool ?? []).isEmpty
        let shouldRecurate = hasCandidates && (snap.carouselItems.isEmpty || snapSlot != currentSlot)
        let initialCarousel = snap.carouselItems
        let previousIds = shouldRecurate ? ServerHomeCacheStore.resolvedPreviousHeroIds(from: snap, targetSlot: currentSlot) : []
        let recentIdSet = Set(previousIds)
        let extraPool = snap.heroCandidatePool ?? []

        HomeArtworkPrewarmer.shared.prewarmHome(
            server: server,
            carouselItems: snap.carouselItems,
            libraryViews: snap.libraryViews,
            resumeItems: snap.resumeItems,
            nextUpItems: snap.nextUpItems,
            latestByLibrary: snap.latestByLibrary
        )

        Task.detached(priority: .userInitiated) { [weak self] in
            let nextCarousel: [EmbyItem]
            if shouldRecurate {
                nextCarousel = HomeHeroCurator.selectHeroItems(
                    libraryViews: snap.libraryViews,
                    latestByLibrary: snap.latestByLibrary,
                    extraCandidates: extraPool,
                    fallbackResumes: snap.resumeItems,
                    serverName: serverName,
                    explicitAnimeMode: explicitAnime,
                    rotationSlot: currentSlot,
                    recentlyShownIds: recentIdSet
                )
                if !nextCarousel.isEmpty {
                    HomeArtworkPrewarmer.shared.prewarmShelfItems(
                        server: server,
                        items: Array(nextCarousel.prefix(2)),
                        kind: .backdrop,
                        maxWidth: 2200,
                        priority: .veryHigh,
                        maxCount: 2
                    )
                }
            } else {
                nextCarousel = initialCarousel
            }
            let cached = await MultiPlatformRatingService.shared.cachedRatingsByItemId(for: nextCarousel)
            await MainActor.run {
                guard let self,
                      self.homeCurationGeneration == curationGeneration,
                      self.openedServerId == targetServerId else { return }
                if shouldRecurate && !nextCarousel.isEmpty {
                    if self.carouselItems != nextCarousel {
                        self.carouselItems = nextCarousel
                    }
                    var updatedSnap = snap
                    updatedSnap.carouselItems = nextCarousel
                    updatedSnap.heroRotationSlot = currentSlot
                    updatedSnap.previousHeroIds = previousIds
                    ServerHomeCacheStore.shared.save(updatedSnap, for: targetServerId, explicitAnimeMode: explicitAnime)
                }
                if !cached.isEmpty {
                    self.mergeRatingsBatch(cached)
                }
            }
        }
    }

    /// Rotates the active server's hero carousel when a new hourly rotation slot is entered.
    func rotateHomeCarouselIfNeededForCurrentHour() {
        guard !isLoadingHome,
              let server = activeServer,
              openedServerId == server.id,
              let snap = ServerHomeCacheStore.shared.cachedSnapshotInMemory(for: server.id) else {
            return
        }
        let currentSlot = HomeHeroCurator.rotationSlot()
        let snapSlot = snap.heroRotationSlot ?? HomeHeroCurator.rotationSlot(for: snap.cachedAt)
        guard snapSlot != currentSlot,
              (!snap.latestByLibrary.isEmpty || !(snap.heroCandidatePool ?? []).isEmpty) else {
            return
        }

        homeCurationGeneration &+= 1
        let curationGeneration = homeCurationGeneration
        let targetServerId = server.id
        let serverName = server.name
        let explicitAnime = DonbyAppExtensionCenter.shared.plugin?.isAnimeModeActive(for: server)
        let previousIds = ServerHomeCacheStore.resolvedPreviousHeroIds(from: snap, targetSlot: currentSlot)
        let recentIdSet = Set(previousIds)
        let extraPool = snap.heroCandidatePool ?? []

        Task.detached(priority: .utility) { [weak self] in
            let nextCarousel = HomeHeroCurator.selectHeroItems(
                libraryViews: snap.libraryViews,
                latestByLibrary: snap.latestByLibrary,
                extraCandidates: extraPool,
                fallbackResumes: snap.resumeItems,
                serverName: serverName,
                explicitAnimeMode: explicitAnime,
                rotationSlot: currentSlot,
                recentlyShownIds: recentIdSet
            )
            guard !nextCarousel.isEmpty else { return }
            let cachedRatings = await MultiPlatformRatingService.shared.cachedRatingsByItemId(for: nextCarousel)
            await MainActor.run {
                guard let self,
                      self.homeCurationGeneration == curationGeneration,
                      self.openedServerId == targetServerId else { return }
                var updatedSnap = snap
                updatedSnap.carouselItems = nextCarousel
                updatedSnap.heroRotationSlot = currentSlot
                updatedSnap.previousHeroIds = previousIds
                ServerHomeCacheStore.shared.save(updatedSnap, for: targetServerId, explicitAnimeMode: explicitAnime)
                if self.carouselItems != nextCarousel {
                    self.carouselItems = nextCarousel
                    HomeArtworkPrewarmer.shared.prewarmShelfItems(
                        server: server, items: Array(nextCarousel.prefix(2)),
                        kind: .backdrop, maxWidth: 2200, priority: .veryHigh, maxCount: 2
                    )
                }
                if !cachedRatings.isEmpty { self.mergeRatingsBatch(cachedRatings) }
            }
        }
    }

    public func selectSidebarModule(_ tab: MainNavigationTab) {
        cancelPendingPlaybackStart()
        homeCurationGeneration &+= 1
        openedServerId = nil
        selectedLibrary = nil
        detailStack.removeAll()
        detailOfflineFocusIds.removeAll()
        detailFocusedEpisodeMemory.removeAll()
        detailServerIdBySeriesKey.removeAll()
        selectedTab = tab

        if tab == .files {
            if !defaultFilesFolderId.isEmpty, let folder = localFolders.first(where: { $0.id.uuidString == defaultFilesFolderId }) {
                browsingFolder = folder
            } else {
                browsingFolder = nil
            }
        }
    }

    public func toggleSidebarTabPin(_ tab: MainNavigationTab) {
        let willPin = !pinnedSidebarTabs.contains(tab)
        let next = SidebarOrderingPolicy.togglingTabPin(
            tab,
            order: sidebarTabOrder,
            pinned: pinnedSidebarTabs
        )
        sidebarTabOrder = next.order
        pinnedSidebarTabs = next.pinned
        SidebarOrderingPolicy.saveSidebarTabLayout(order: next.order, pinned: next.pinned)
        showToast(willPin ? L10n.f("home.scoped.text.002", "已置顶 %@", "\(tab.title)") : L10n.f("home.scoped.text.001", "已取消置顶 %@", "\(tab.title)"), icon: willPin ? "pin.fill" : "pin.slash")
    }

    public func moveSidebarTab(dragged: MainNavigationTab, toTarget: MainNavigationTab, persist: Bool = true) {
        let nextOrder = SidebarOrderingPolicy.movingTab(
            dragged: dragged,
            toTarget: toTarget,
            order: sidebarTabOrder,
            pinned: pinnedSidebarTabs
        )
        guard nextOrder != sidebarTabOrder else { return }
        sidebarTabOrder = nextOrder
        if persist {
            SidebarOrderingPolicy.saveSidebarTabLayout(order: nextOrder, pinned: pinnedSidebarTabs)
        }
    }

    public func commitSidebarTabLayoutToDisk() {
        SidebarOrderingPolicy.saveSidebarTabLayout(order: sidebarTabOrder, pinned: pinnedSidebarTabs)
    }

    public func resetSidebarTabLayout() {
        let next = SidebarOrderingPolicy.resetSidebarTabLayout()
        sidebarTabOrder = next.order
        pinnedSidebarTabs = next.pinned
        showToast(L10n.t("home.scoped.toast.003", "已恢复导航默认顺序"), icon: "arrow.counterclockwise")
    }

    // MARK: - Cross-Server Ownership Resolution & Detail Stack Navigation

    public func resolvedOwningServer(
        for item: EmbyItem?,
        preferredServer: EmbyServerConfig? = nil,
        preferredServerId: UUID? = nil,
        offlineServerId: UUID? = nil,
        cachedServerId: UUID? = nil,
        allowUnrelatedActiveFallback: Bool = true
    ) -> EmbyServerConfig? {
        if let preferredServer, !preferredServer.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return preferredServer
        }
        let detailKey = item.map { Self.detailSeriesKey(for: $0) }
        let rememberedDetailServerId = detailKey.flatMap { detailServerIdBySeriesKey[$0] }
        let effectiveOfflineServerId: UUID? = offlineServerId ?? {
            guard let item else { return nil }
            if let direct = DonbyDownloadManager.shared.entries.first(where: {
                $0.itemId == item.id || ($0.hydratedItemSnapshot.seriesId != nil && $0.hydratedItemSnapshot.seriesId == item.id)
            }) {
                return direct.serverId
            }
            return nil
        }()
        return EmbyServerOwnershipResolver.resolveServer(
            servers: servers,
            preferredServerId: preferredServerId ?? rememberedDetailServerId,
            itemServerId: item?.serverId,
            itemId: item?.id,
            uhdMediaType: item?.uhdMediaType,
            offlineServerId: effectiveOfflineServerId,
            cachedServerId: cachedServerId,
            activeServerId: activeServerId,
            allowUnrelatedActiveFallback: allowUnrelatedActiveFallback
        )
    }

    public func resolvedDetailServer(for item: EmbyItem, offlineGroupServerId: UUID? = nil) -> EmbyServerConfig? {
        resolvedOwningServer(
            for: item,
            offlineServerId: offlineGroupServerId,
            allowUnrelatedActiveFallback: true
        ) ?? activeServer
    }

    public func openDetail(for item: EmbyItem, serverId: UUID? = nil, preferOfflineFocus: Bool = false) {
        cancelPendingPlaybackStart()
        let resolvedServer = resolvedOwningServer(for: item, preferredServerId: serverId)
        let entry = normalizedDetailEntry(for: item).withServerIdFallback(resolvedServer?.canonicalServerTag)
        if entry.isSeries { TraktSyncManager.shared.registerSeriesMetadata(entry) }
        if preferOfflineFocus { detailOfflineFocusIds.insert(entry.id) } else { detailOfflineFocusIds.remove(entry.id) }
        let key = Self.detailSeriesKey(for: entry)
        if let sid = serverId ?? resolvedServer?.id {
            detailServerIdBySeriesKey[key] = sid
        }
        if item.isEpisode {
            detailFocusedEpisodeMemory[key] = (seasonNumber: item.parentIndexNumber, episodeId: item.id)
        } else {
            detailFocusedEpisodeMemory.removeValue(forKey: key)
        }
        if let last = detailStack.last, last.id == entry.id { return }
        detailStack.append(entry)
    }

    public func popDetail() {
        cancelPendingPlaybackStart()
        if let popped = detailStack.popLast() {
            detailOfflineFocusIds.remove(popped.id)
            let key = Self.detailSeriesKey(for: popped)
            detailFocusedEpisodeMemory.removeValue(forKey: key)
            if !detailStack.contains(where: { Self.detailSeriesKey(for: $0) == key }) {
                detailServerIdBySeriesKey.removeValue(forKey: key)
            }
        }
    }

    public func cachedSeriesCollection(forItemId id: String) -> SeriesCollectionInfo? {
        seriesCollectionCacheById[id]
    }

    public func storeSeriesCollection(_ info: SeriesCollectionInfo, forItemId id: String? = nil) {
        if seriesCollectionCacheById.count >= 48 {
            seriesCollectionCacheById.removeAll(keepingCapacity: true)
        }
        seriesCollectionCacheById[info.id] = info
        if let id, !id.isEmpty {
            seriesCollectionCacheById[id] = info
        }
        if let boxId = info.boxSetItem?.id, !boxId.isEmpty {
            seriesCollectionCacheById[boxId] = info
        }
    }

    public func openSeriesCollection(_ info: SeriesCollectionInfo) {
        storeSeriesCollection(info)
        let entry = info.boxSetItem ?? info.makeSyntheticBoxSetItem()
        openDetail(for: entry, serverId: info.primaryServerId)
    }

    public func popToRootDetail() {
        cancelPendingPlaybackStart()
        detailStack.removeAll()
        detailOfflineFocusIds.removeAll()
        detailFocusedEpisodeMemory.removeAll()
        detailServerIdBySeriesKey.removeAll()
    }

    public func toggleFavorite(for item: EmbyItem, serverOverride: EmbyServerConfig? = nil) async -> EmbyItem {
        guard let server = resolvedOwningServer(for: item, preferredServer: serverOverride) else { return item }
        var updated = item
        let newFav = !(item.userData?.isFavorite ?? false)
        var uData = updated.userData ?? EmbyUserData()
        uData.isFavorite = newFav
        updated.userData = uData

        if let ext = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
            try? await ext.setFavorite(server: server, item: item, isFavorite: newFav)
        } else {
            try? await EmbyClient.shared.setFavorite(server: server, itemId: item.id, isFavorite: newFav)
        }
        if server.id == activeServerId {
            if newFav {
                if !favoriteItems.contains(where: { $0.id == updated.id }) { favoriteItems.insert(updated, at: 0) }
            } else {
                favoriteItems.removeAll { $0.id == updated.id }
            }
        }
        showToast(newFav ? L10n.t("home.scoped.text.005", "已添加到收藏夹") : L10n.t("home.scoped.text.004", "已从收藏夹移除"), icon: newFav ? "heart.fill" : "heart.slash")
        return updated
    }

    public func togglePlayed(for item: EmbyItem, serverOverride: EmbyServerConfig? = nil) async -> EmbyItem {
        var updated = item
        let newPlayed = !(item.userData?.played ?? false)
        var uData = updated.userData ?? EmbyUserData()
        uData.played = newPlayed
        if newPlayed { uData.playbackPositionTicks = 0 }
        updated.userData = uData

        DonbyDownloadManager.shared.updateOfflinePlaybackProgress(
            itemId: item.id,
            played: newPlayed,
            positionSeconds: newPlayed ? nil : 0,
            durationSeconds: nil,
            persistDiskNow: true
        )

        if let server = resolvedOwningServer(for: item, preferredServer: serverOverride),
           !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let ext = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
                try? await ext.setPlayed(server: server, item: item, isPlayed: newPlayed)
            } else {
                try? await EmbyClient.shared.setPlayed(server: server, itemId: item.id, played: newPlayed)
            }
        }
        TraktSyncManager.shared.syncTogglePlayed(item: item, isPlayed: newPlayed)
        showToast(newPlayed ? L10n.t("home.scoped.text.007", "已标记为已观看") : L10n.t("home.scoped.text.006", "已标记为未观看"), icon: "checkmark.circle.fill")
        return updated
    }
}
