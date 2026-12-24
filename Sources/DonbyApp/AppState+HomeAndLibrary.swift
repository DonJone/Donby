import Foundation
import DonbyCore
import DonbyNetwork
import DonbyMetalRenderer

extension AppState {
    public var allLoadedMediaItems: [EmbyItem] {
        var seen = Set<String>()
        var result: [EmbyItem] = []
        var sources = [carouselItems, resumeItems, nextUpItems, favoriteItems] + Array(latestByLibrary.values)
        if let srv = activeServer, isUsingUHDExtension(for: srv),
           let extLists = DonbyAppExtensionCenter.shared.plugin?.extraHomeItemLists() {
            sources.append(contentsOf: extLists)
        }
        for list in sources {
            for item in list where !seen.contains(item.id) {
                seen.insert(item.id)
                result.append(item)
            }
        }
        return result
    }

    public func addRecentMedia(name: String, urlString: String, isLocal: Bool) {
        urlMediaItems.removeAll { $0.urlString == urlString }
        let newItem = LocalOrURLMediaItem(name: name, urlString: urlString, isLocalFile: isLocal, addedAt: Date())
        urlMediaItems.insert(newItem, at: 0)
        showToast(L10n.f("home.app.toast.001", "已加入播放列表: %@", "\(name)"), icon: isLocal ? "film" : "link")
    }

    public func deleteRecentMedia(id: UUID) {
        urlMediaItems.removeAll { $0.id == id }
    }

    public func addIPTVChannel(name: String, group: String, urlString: String) {
        let cleanGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        let newChannel = IPTVChannelItem(name: name, group: cleanGroup.isEmpty ? L10n.t("home.app.text.002", "自定义") : cleanGroup, urlString: urlString)
        iptvChannels.append(newChannel)
        showToast(L10n.f("home.app.toast.003", "已添加频道: %@", "\(name)"), icon: "sparkles.tv")
    }

    public func deleteIPTVChannel(id: UUID) {
        iptvChannels.removeAll { $0.id == id }
    }

    public func importM3UContent(_ content: String) {
        let lines = content.components(separatedBy: .newlines)
        var existingURLs = Set(iptvChannels.map(\.urlString))
        var newChannels: [IPTVChannelItem] = []
        var currentName: String? = nil
        var currentGroup = L10n.t("home.app.text.004", "导入频道")

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if line.hasPrefix("#EXTINF:") {
                // Extract group-title
                if let groupRange = line.range(of: "group-title=\"") {
                    let sub = line[groupRange.upperBound...]
                    if let endQuote = sub.firstIndex(of: "\"") {
                        currentGroup = String(sub[..<endQuote])
                    }
                }
                // Extract channel name after comma
                if let commaIdx = line.lastIndex(of: ",") {
                    let nameSub = line[line.index(after: commaIdx)...].trimmingCharacters(in: .whitespaces)
                    if !nameSub.isEmpty { currentName = nameSub }
                }
            } else if !line.hasPrefix("#") {
                // This is stream URL
                let name = currentName ?? L10n.f("home.app.text.005", "未知频道 %@", "\(newChannels.count + 1)")
                if existingURLs.insert(line).inserted {
                    newChannels.append(IPTVChannelItem(name: name, group: currentGroup, urlString: line))
                }
                currentName = nil
            }
        }

        if !newChannels.isEmpty {
            iptvChannels.append(contentsOf: newChannels)
            showToast(L10n.f("home.app.toast.006", "成功导入 %@ 个 IPTV 频道", "\(newChannels.count)"), icon: "sparkles.tv")
        } else {
            showToast(L10n.t("home.app.toast.007", "未检测到有效 M3U 频道，请检查文件格式"), icon: "exclamationmark.triangle", isError: true)
        }
    }

    public func recordSearchHistory(_ rawQuery: String) {
        let cleaned = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        searchHistory.removeAll { $0.compare(cleaned, options: .caseInsensitive) == .orderedSame }
        searchHistory.insert(cleaned, at: 0)
        if searchHistory.count > 20 {
            searchHistory = Array(searchHistory.prefix(20))
        }
        UserDefaults.standard.set(searchHistory, forKey: searchHistoryStorageKey)
    }

    public func removeSearchHistoryItem(_ term: String) {
        searchHistory.removeAll { $0 == term }
        UserDefaults.standard.set(searchHistory, forKey: searchHistoryStorageKey)
    }

    public func clearSearchHistory() {
        searchHistory.removeAll()
        UserDefaults.standard.removeObject(forKey: searchHistoryStorageKey)
    }

    public func addLocalFolder(url: URL) {
        let path = url.path
        if localFolders.contains(where: { $0.path == path }) {
            showToast(L10n.t("home.app.toast.008", "该文件夹已在列表中"), icon: "folder")
            return
        }
        let bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let name = url.lastPathComponent
        let isFirst = localFolders.isEmpty
        let folder = LocalMediaFolder(name: name, path: path, bookmarkData: bookmark, isPresetDefault: isFirst)
        localFolders.append(folder)
        if isFirst && defaultFilesFolderId.isEmpty {
            defaultFilesFolderId = folder.id.uuidString
        }
        showToast(L10n.f("home.app.toast.009", "已添加本地文件夹: %@", "\(name)"), icon: "folder.badge.plus")
    }

    public func removeLocalFolder(id: UUID) {
        if browsingFolder?.id == id {
            browsingFolder = nil
        }
        if defaultFilesFolderId == id.uuidString {
            defaultFilesFolderId = ""
        }
        localFolders.removeAll { $0.id == id }
        showToast(L10n.t("home.app.toast.010", "已移除该文件夹"), icon: "trash")
    }

    public func relocateLocalFolder(id: UUID, newURL: URL) {
        let path = newURL.path
        guard !localFolders.contains(where: { $0.id != id && $0.path == path }),
              let idx = localFolders.firstIndex(where: { $0.id == id }) else {
            showToast(L10n.t("home.app.toast.011", "该路径已在文件夹列表中"), icon: "folder")
            return
        }
        localFolders[idx].name = newURL.lastPathComponent
        localFolders[idx].path = path
        localFolders[idx].bookmarkData = try? newURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        if browsingFolder?.id == id { browsingFolder = localFolders[idx] }
        showToast(L10n.f("home.app.toast.012", "已重新定位文件夹: %@", "\(localFolders[idx].name)"), icon: "folder")
    }

    public func setPresetDefaultFolder(id: UUID) {
        if defaultFilesFolderId == id.uuidString {
            defaultFilesFolderId = ""
            for i in 0..<localFolders.count {
                localFolders[i].isPresetDefault = false
            }
            showToast(L10n.t("home.app.toast.013", "已取消默认打开文件夹"), icon: "folder")
        } else {
            defaultFilesFolderId = id.uuidString
            for i in 0..<localFolders.count {
                localFolders[i].isPresetDefault = (localFolders[i].id == id)
            }
            showToast(L10n.t("home.app.toast.014", "已设为默认打开文件夹"), icon: "star.fill")
        }
    }

    nonisolated public static let supportedVideoExtensions: Set<String> = ["mp4", "mkv", "mov", "webm", "avi", "m4v", "flv", "ts", "m2ts", "wmv", "iso", "rmvb", "strm"]

    nonisolated public static func countFolderVideos(path: String) -> Int {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var count = 0
        for case let fileURL as URL in enumerator {
            if Task.isCancelled { return count }
            if supportedVideoExtensions.contains(fileURL.pathExtension.lowercased()) { count += 1 }
        }
        return count
    }

    nonisolated public static func scanFolderHierarchy(path: String) -> (subfolders: [LocalMediaFolder], videos: [LocalVideoFileInfo]) {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [])
        }
        var folders: [LocalMediaFolder] = []
        var videos: [LocalVideoFileInfo] = []
        for entryURL in items {
            let res = try? entryURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            if res?.isDirectory == true {
                folders.append(LocalMediaFolder(name: entryURL.lastPathComponent, path: entryURL.path))
                continue
            }
            let ext = entryURL.pathExtension.lowercased()
            if supportedVideoExtensions.contains(ext) {
                let size = Int64(res?.fileSize ?? 0)
                let date = res?.contentModificationDate ?? Date()
                videos.append(LocalVideoFileInfo(name: entryURL.lastPathComponent, path: entryURL.path, fileSizeBytes: size, fileExtension: ext.uppercased(), modifiedDate: date))
            }
        }
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        videos.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (folders, videos)
    }

    nonisolated public static func scanFolderVideos(path: String) -> [LocalVideoFileInfo] {
        scanFolderHierarchy(path: path).videos
    }

    public func loadActiveServerHome(syncDomains: Bool = false, forceRefresh: Bool = false) async {
        guard let server = activeServer else { return }
        homeLoadGeneration &+= 1
        let currentGen = homeLoadGeneration

        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            self.libraryViews = []
            self.carouselItems = []
            self.resumeItems = []
            self.nextUpItems = []
            self.latestByLibrary = [:]
            self.favoriteItems = []
            self.homeErrorMessage = nil
            self.isLoadingHome = false
            return
        }

        let hadCachedHome = !self.libraryViews.isEmpty || !self.carouselItems.isEmpty
        if !hadCachedHome {
            isLoadingHome = true
        }
        if forceRefresh {
            ArtworkDownloadManager.shared.clearNegativeCache()
            HomeArtworkPrewarmer.shared.invalidateCoverValidationCooldown()
        }
        homeErrorMessage = nil

        if let baseURL = URL(string: server.activeBaseURL) {
            ArtworkDownloadManager.shared.prewarmOrigin(for: baseURL, server: server)
        }
        if syncDomains && autoSyncDomains {
            Task { await syncExtDomains(for: server.id, showFeedback: false) }
        }
        Task { await refreshServerCapabilities(for: server) }
        Task.detached(priority: .userInitiated) { DKMetalLayerView.prewarmPipelines() }
        if let extProvider = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
            Task { await extProvider.prewarmPlayback(server: server, item: nil) }
        } else {
            Task { await EmbyClient.shared.prewarmConnection(server: server) }
        }

        if isUsingUHDExtension(for: server), let ext = DonbyAppExtensionCenter.shared.plugin {
            await ext.loadHomeContent(
                for: server,
                appState: self,
                isCurrentGeneration: { [weak self] in self?.homeLoadGeneration == currentGen }
            )
            return
        }

        // Standard Emby mode (also seamless fallback when optional UHD extension is disabled):
        // If current token/userId is invalid for standard Emby API (e.g. switched from UHD JWT session),
        // transparently re-authenticate over standard Emby using saved credentials.
        var activeEmbyServer = server
        func authenticateEmbyFallback(_ target: EmbyServerConfig) async -> EmbyServerConfig? {
            guard !target.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !target.password.isEmpty else { return nil }
            var candidateURLs: [String] = [target.activeBaseURL, target.mainLineURL]
            for line in target.backupLines {
                candidateURLs.append(line.url)
            }
            var seen = Set<String>()
            let uniqueCandidates = candidateURLs.filter { !$0.isEmpty && seen.insert($0).inserted }
            for baseURL in uniqueCandidates {
                if let auth = try? await EmbyClient.shared.authenticate(
                    baseURL: baseURL,
                    username: target.username,
                    password: target.password
                ), let token = auth.accessToken, !token.isEmpty {
                    var updated = target
                    updated.accessToken = token
                    if let uid = auth.user?.id, !uid.isEmpty { updated.userId = uid }
                    if let sId = auth.serverId ?? auth.user?.serverId, !sId.isEmpty { updated.serverId = sId }
                    if let matchedLine = updated.backupLines.first(where: { $0.url == baseURL }) {
                        updated.selectedLineId = matchedLine.id
                    } else if baseURL != updated.activeBaseURL, let parsed = URL(string: baseURL), let h = parsed.host {
                        updated.host = h
                        updated.isHttps = (parsed.scheme?.lowercased() != "http")
                        updated.port = parsed.port ?? (updated.isHttps ? 443 : 80)
                        updated.selectedLineId = nil
                    }
                    if let idx = self.servers.firstIndex(where: { $0.id == target.id }) {
                        var patched = self.servers[idx]
                        patched.accessToken = updated.accessToken
                        if !updated.userId.isEmpty { patched.userId = updated.userId }
                        if !updated.serverId.isEmpty { patched.serverId = updated.serverId }
                        patched.selectedLineId = updated.selectedLineId
                        patched.host = updated.host
                        patched.port = updated.port
                        patched.isHttps = updated.isHttps
                        self.performWithoutHomeShelfRefresh {
                            self.servers[idx] = patched
                        }
                    }
                    return updated
                }
            }
            return nil
        }

        if activeEmbyServer.accessToken.isEmpty || activeEmbyServer.userId.isEmpty {
            if let authed = await authenticateEmbyFallback(activeEmbyServer) {
                activeEmbyServer = authed
            }
        }

        let embyServerForHome: EmbyServerConfig
        let initialViews: [EmbyItem]
        do {
            initialViews = try await EmbyClient.shared.fetchViews(server: activeEmbyServer)
            embyServerForHome = activeEmbyServer
        } catch {
            if let authed = await authenticateEmbyFallback(activeEmbyServer) {
                do {
                    initialViews = try await EmbyClient.shared.fetchViews(server: authed)
                    embyServerForHome = authed
                } catch {
                    guard currentGen == homeLoadGeneration else { return }
                    self.homeErrorMessage = error.localizedDescription
                    self.isLoadingHome = false
                    return
                }
            } else {
                guard currentGen == homeLoadGeneration else { return }
                self.homeErrorMessage = error.localizedDescription
                self.isLoadingHome = false
                return
            }
        }

        // Update library item counts in background so large servers (400k+ episodes) never block homepage UI
        Task {
            if let counts = try? await EmbyClient.shared.fetchCounts(server: embyServerForHome),
               let idx = self.servers.firstIndex(where: { $0.id == embyServerForHome.id }) {
                let newMovies = counts.movieCount ?? self.servers[idx].movieCount
                let newEpisodes = counts.episodeCount ?? counts.seriesCount ?? self.servers[idx].episodeCount
                if self.servers[idx].movieCount != newMovies || self.servers[idx].episodeCount != newEpisodes {
                    var patched = self.servers[idx]
                    patched.movieCount = newMovies
                    patched.episodeCount = newEpisodes
                    self.performWithoutHomeShelfRefresh {
                        self.servers[idx] = patched
                    }
                }
            }
        }

        do {
            enum EmbyHomeChunk: Sendable {
                case resumes([EmbyItem]), nextUp([EmbyItem]), favorites([EmbyItem]), latest(String, [EmbyItem], String?)
            }

            async let topMoviesTask = EmbyClient.shared.fetchItems(
                server: embyServerForHome, includeItemTypes: "Movie", sortBy: "CriticRating,CommunityRating", sortOrder: "Descending", limit: 48
            )
            async let topSeriesTask = EmbyClient.shared.fetchItems(
                server: embyServerForHome, includeItemTypes: "Series", sortBy: "CriticRating,CommunityRating", sortOrder: "Descending", limit: 48
            )

            let views = initialViews
            guard currentGen == homeLoadGeneration else { return }
            if !hadCachedHome {
                if self.libraryViews != views { self.libraryViews = views }
                HomeArtworkPrewarmer.shared.prewarmShelfItems(
                    server: embyServerForHome, items: views, kind: .primary, maxWidth: 440, priority: .high, maxCount: 6
                )
            }

            var resumes: [EmbyItem] = []; var nextUps: [EmbyItem] = []; var favs: [EmbyItem] = []
            var latestMap: [String: [EmbyItem]] = [:]; var failedLatestCount = 0; var firstLatestError: String?

            await withTaskGroup(of: EmbyHomeChunk.self) { group in
                group.addTask { .resumes((try? await EmbyClient.shared.fetchResumeItems(server: embyServerForHome, limit: 16)) ?? []) }
                group.addTask { .nextUp((try? await EmbyClient.shared.fetchNextUp(server: embyServerForHome, limit: 16)) ?? []) }
                group.addTask { .favorites((try? await EmbyClient.shared.fetchItems(server: embyServerForHome, isFavorite: true, limit: 24))?.items ?? []) }
                for view in views {
                    group.addTask { [hideWatchedInLatest] in
                        do {
                            let items = try await EmbyClient.shared.fetchLatestItems(
                                server: embyServerForHome, parentId: view.id, limit: 16, hidePlayed: hideWatchedInLatest
                            )
                            return .latest(view.id, items, nil)
                        } catch { return .latest(view.id, [], error.localizedDescription) }
                    }
                }
                var warmedLatestShelves = 0
                for await chunk in group {
                    guard currentGen == self.homeLoadGeneration else { return }
                    switch chunk {
                    case .resumes(let items):
                        resumes = items
                        if !hadCachedHome {
                            performBatchedHomeShelfUpdate { if self.resumeItems != items { self.resumeItems = items } }
                            HomeArtworkPrewarmer.shared.prewarmShelfItems(
                                server: embyServerForHome, items: items, kind: .thumb, maxWidth: 500, priority: .high, maxCount: 6
                            )
                        }
                    case .nextUp(let items):
                        nextUps = items
                        if !hadCachedHome && self.nextUpItems != items { self.nextUpItems = items }
                    case .favorites(let items):
                        favs = items
                        if !hadCachedHome && self.favoriteItems != items { self.favoriteItems = items }
                    case .latest(let viewId, let items, let errMsg):
                        if let errMsg { failedLatestCount += 1; if firstLatestError == nil { firstLatestError = errMsg } }
                        latestMap[viewId] = items
                        if !hadCachedHome {
                            if self.latestByLibrary[viewId] != items { self.latestByLibrary[viewId] = items }
                            if self.carouselItems.isEmpty, !items.isEmpty {
                                let preliminary = HomeHeroCurator.selectHeroItems(
                                    libraryViews: views, latestByLibrary: latestMap, fallbackResumes: resumes,
                                    serverName: embyServerForHome.name, explicitAnimeMode: nil,
                                    rotationSlot: HomeHeroCurator.rotationSlot()
                                )
                                if !preliminary.isEmpty {
                                    let heroSlice = Array(preliminary.prefix(8))
                                    self.carouselItems = heroSlice
                                    HomeArtworkPrewarmer.shared.prewarmShelfItems(
                                        server: embyServerForHome, items: Array(heroSlice.prefix(2)),
                                        kind: .backdrop, maxWidth: 2200, priority: .veryHigh, maxCount: 2
                                    )
                                }
                            }
                            if warmedLatestShelves < 3, !items.isEmpty {
                                let pri: Operation.QueuePriority = warmedLatestShelves == 0 ? .high : .normal
                                HomeArtworkPrewarmer.shared.prewarmShelfItems(
                                    server: embyServerForHome, items: items, kind: .primary, maxWidth: 360, priority: pri, maxCount: 8
                                )
                                warmedLatestShelves += 1
                            }
                        }
                    }
                }
            }

            let topMovies = (try? await topMoviesTask)?.items ?? []
            let topSeries = (try? await topSeriesTask)?.items ?? []
            guard currentGen == homeLoadGeneration else { return }
            let hasAnyShelfItems = !resumes.isEmpty || !nextUps.isEmpty || !favs.isEmpty
                || latestMap.values.contains(where: { !$0.isEmpty }) || !topMovies.isEmpty || !topSeries.isEmpty
            if !hasAnyShelfItems, failedLatestCount > 0, let firstLatestError {
                self.homeErrorMessage = L10n.f("home.app.text.015", "媒体库数据加载失败：%@", "\(firstLatestError)"); self.isLoadingHome = false; return
            }
            finalizeHomeContent(
                for: server.id,
                libraryViews: views,
                resumeItems: resumes,
                nextUpItems: nextUps,
                favoriteItems: favs,
                latestByLibrary: latestMap,
                extraHeroCandidates: topMovies + topSeries,
                serverName: embyServerForHome.name,
                explicitAnimeMode: nil
            )
        } catch {
            guard currentGen == homeLoadGeneration else { return }
            self.homeErrorMessage = error.localizedDescription
            self.isLoadingHome = false
        }
    }

    /// Canonical home finalizer: curates `carouselItems` strictly from library shelves + top-rated pools
    /// via `HomeHeroCurator` (never from extension hot/promotional feeds), persists snapshot, and
    /// asynchronously enriches top candidates with multi-platform ratings (TMDB / IMDb / RT / Metacritic / Letterboxd / Douban / Trakt / Cinemeta).
    public func finalizeHomeContent(
        for serverId: UUID,
        libraryViews: [EmbyItem],
        resumeItems: [EmbyItem],
        nextUpItems: [EmbyItem],
        favoriteItems: [EmbyItem],
        latestByLibrary: [String: [EmbyItem]],
        extraHeroCandidates: [EmbyItem] = [],
        serverName: String? = nil,
        explicitAnimeMode: Bool? = nil
    ) {
        homeCurationGeneration &+= 1
        let curationGeneration = homeCurationGeneration
        let loadGeneration = homeLoadGeneration

        performBatchedHomeShelfUpdate {
            if self.libraryViews != libraryViews { self.libraryViews = libraryViews }
            if self.resumeItems != resumeItems { self.resumeItems = resumeItems }
            if self.nextUpItems != nextUpItems { self.nextUpItems = nextUpItems }
            if self.favoriteItems != favoriteItems { self.favoriteItems = favoriteItems }
            if self.latestByLibrary != latestByLibrary { self.latestByLibrary = latestByLibrary }
        }

        let targetServer = self.servers.first(where: { $0.id == serverId })
        let resolvedServerName = serverName ?? targetServer?.name
        let apiKey = self.mdblistAPIKey
        let preset = self.preferredVersionPreset
        let cache302 = self.enable302Cache
        ServerHomeCacheStore.shared.markSyncedNow(for: serverId, explicitAnimeMode: explicitAnimeMode)

        if let activeSrv = targetServer {
            HomeArtworkPrewarmer.shared.prewarmHome(
                server: activeSrv,
                carouselItems: self.carouselItems,
                libraryViews: libraryViews,
                resumeItems: resumeItems,
                nextUpItems: nextUpItems,
                latestByLibrary: latestByLibrary
            )
            HomeArtworkPrewarmer.shared.revalidateLibraryCoversIfNeeded(
                server: activeSrv,
                libraries: libraryViews,
                force: false
            )
            PlaybackIntentCoordinator.shared.warmServerOnConnectOrLaunch(server: activeSrv)
            var seenContinue = Set<String>()
            let continueCandidates = (resumeItems + nextUpItems).filter { seenContinue.insert($0.id).inserted }
            PlaybackIntentCoordinator.shared.warmShelfCandidates(
                server: activeSrv,
                items: continueCandidates,
                preferredPreset: preset,
                enable302Cache: cache302
            )
        }

        scheduleHomeCurationAndRatingsEnrichment(
            for: serverId,
            curationGeneration: curationGeneration,
            loadGeneration: loadGeneration,
            libraryViews: libraryViews,
            resumeItems: resumeItems,
            nextUpItems: nextUpItems,
            favoriteItems: favoriteItems,
            latestByLibrary: latestByLibrary,
            extraHeroCandidates: extraHeroCandidates,
            serverName: resolvedServerName,
            explicitAnimeMode: explicitAnimeMode,
            apiKey: apiKey,
            targetServer: targetServer
        )
    }

    /// Loads (from disk/memory cache or remote enrichment) multi-platform ratings for a single hero item
    /// and caches the result on `multiPlatformRatingsByItemId`.
    public func ensureMultiPlatformRating(
        for item: EmbyItem,
        server: EmbyServerConfig?
    ) async -> MultiPlatformRatings? {
        let apiKey = self.mdblistAPIKey
        let hasKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(ProcessInfo.processInfo.environment["DONBY_MDBLIST_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        if let existing = multiPlatformRatingsByItemId[item.id] {
            if !existing.needsEnrichmentUpgrade(hasMDBListKey: hasKey) {
                return existing
            }
        }

        if let cached = await MultiPlatformRatingService.shared.cachedRating(for: item) {
            self.multiPlatformRatingsByItemId[item.id] = cached
            if !cached.needsEnrichmentUpgrade(hasMDBListKey: hasKey) {
                return cached
            }
        }

        var bridgedImdb: String? = MultiPlatformRatingService.resolvedProviderId(in: item.providerIds, key: "imdb")
        if bridgedImdb == nil,
           let srv = server ?? activeServer,
           let plugin = DonbyAppExtensionCenter.shared.plugin,
           plugin.isActive(for: srv) {
            let resolvedMap = await plugin.resolveImdbIds(for: [item], server: srv, maxCount: 1)
            bridgedImdb = resolvedMap[item.id]
        }

        let enriched = await MultiPlatformRatingService.shared.enrichRating(
            for: item,
            mdblistAPIKey: apiKey,
            resolvedImdbId: bridgedImdb
        )
        if let enriched {
            self.multiPlatformRatingsByItemId[item.id] = enriched
        }
        return enriched ?? self.multiPlatformRatingsByItemId[item.id]
    }

    public static func detailSeriesKey(for item: EmbyItem) -> String {
        item.isSeries ? item.id : (item.seriesId ?? item.id)
    }

    public func rememberDetailFocusedEpisode(seriesKey: String, seasonNumber: Int?, episodeId: String) {
        guard !seriesKey.isEmpty, !episodeId.isEmpty else { return }
        detailFocusedEpisodeMemory[seriesKey] = (seasonNumber: seasonNumber, episodeId: episodeId)
    }

    public func detailFocusedEpisode(forSeriesKey seriesKey: String) -> (seasonNumber: Int?, episodeId: String)? {
        detailFocusedEpisodeMemory[seriesKey]
    }

    public func updateDetailFocusedEpisodeIfActive(forItem item: EmbyItem) {
        let key = Self.detailSeriesKey(for: item)
        let hasActiveSeriesDetail = detailStack.contains { Self.detailSeriesKey(for: $0) == key }
        guard hasActiveSeriesDetail, item.isEpisode else { return }
        detailFocusedEpisodeMemory[key] = (seasonNumber: item.parentIndexNumber, episodeId: item.id)
    }

    private func cachedSeriesItem(withId seriesId: String) -> EmbyItem? {
        carouselItems.first(where: { $0.id == seriesId && $0.isSeries })
            ?? favoriteItems.first(where: { $0.id == seriesId && $0.isSeries })
            ?? latestByLibrary.values.lazy.compactMap { $0.first(where: { $0.id == seriesId && $0.isSeries }) }.first
    }

    func normalizedDetailEntry(for item: EmbyItem) -> EmbyItem {
        guard item.isEpisode,
              let sid = item.seriesId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return item }
        if let cached = cachedSeriesItem(withId: sid) { return cached }
        let title = (item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? item.seriesName! : item.name
        return EmbyItem(
            id: sid, name: title, serverId: item.serverId, type: "Series",
            imageTags: item.seriesPrimaryImageTag.map { ["Primary": $0] },
            backdropImageTags: item.parentBackdropImageTags,
            uhdPosterURL: item.uhdPosterURL, uhdBackdropURL: item.uhdBackdropURL,
            uhdLogoURL: item.uhdLogoURL, uhdMediaType: item.uhdMediaType != nil ? "tv" : nil
        )
    }
}

// MARK: - Multi-Tier Server Home Cache Store
public final class ServerHomeCacheStore {
    public static let shared = ServerHomeCacheStore()
    var inMemorySnapshots: [UUID: ServerHomeSnapshot] = [:]
    let cacheDirectoryURL: URL

    public struct ServerHomeSnapshot: Codable {
        public var libraryViews: [EmbyItem]
        public var resumeItems: [EmbyItem]
        public var nextUpItems: [EmbyItem]
        public var favoriteItems: [EmbyItem]
        public var latestByLibrary: [String: [EmbyItem]]
        public var carouselItems: [EmbyItem]
        public var cachedAt: Date
        public var heroCandidatePool: [EmbyItem]? = nil
        public var heroRotationSlot: Int64? = nil
        public var previousHeroIds: [String]? = nil
    }

    private init() {
        let base = DonbyStoragePaths.cachesDirectoryURL
        let dir = base.appendingPathComponent("com.don.Donby/ServerHomeCache", isDirectory: true)
        self.cacheDirectoryURL = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
    }

    public func snapshot(for serverId: UUID) -> ServerHomeSnapshot? {
        if let mem = inMemorySnapshots[serverId] {
            return mem
        }
        let file = cacheDirectoryURL.appendingPathComponent("home_\(serverId.uuidString).json")
        if let data = try? Data(contentsOf: file),
           let snap = try? JSONDecoder().decode(ServerHomeSnapshot.self, from: data) {
            inMemorySnapshots[serverId] = snap
            return snap
        }
        return nil
    }

    public func save(_ snapshot: ServerHomeSnapshot, for serverId: UUID) {
        inMemorySnapshots[serverId] = snapshot
        DispatchQueue.global(qos: .utility).async { [cacheDirectoryURL] in
            let file = cacheDirectoryURL.appendingPathComponent("home_\(serverId.uuidString).json")
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    public func clear(for serverId: UUID) {
        inMemorySnapshots.removeValue(forKey: serverId)
        Task { @MainActor in
            self.clearModeCache(for: serverId)
        }
        DispatchQueue.global(qos: .utility).async { [cacheDirectoryURL] in
            let prefix = "home_\(serverId.uuidString)"
            if let urls = try? FileManager.default.contentsOfDirectory(
                at: cacheDirectoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for url in urls where url.lastPathComponent.hasPrefix(prefix) && url.pathExtension == "json" {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }
}
