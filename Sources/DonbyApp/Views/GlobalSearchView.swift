import SwiftUI
import DonbyCore
import DonbyNetwork

private struct ServerSearchResultGroup: Identifiable, Equatable, Sendable {
    let server: EmbyServerConfig
    let items: [EmbyItem]

    var id: UUID { server.id }
}

private struct GlobalSearchSnapshot: Equatable, Sendable {
    let query: String
    let filterChip: String
    let scopeKey: String
    let serverGroups: [ServerSearchResultGroup]
    let mediaFiles: [LocalOrURLMediaItem]
    let iptvChannels: [IPTVChannelItem]

    var totalCount: Int {
        serverGroups.reduce(0) { $0 + $1.items.count } + mediaFiles.count + iptvChannels.count
    }

    static let empty = GlobalSearchSnapshot(
        query: "",
        filterChip: "全部",
        scopeKey: "all",
        serverGroups: [],
        mediaFiles: [],
        iptvChannels: []
    )
}

private struct RemoteSearchResultBucket: Equatable, Sendable {
    let scopeKey: String
    let normalizedQuery: String
    let resultsByServerId: [UUID: [EmbyItem]]

    static let empty = RemoteSearchResultBucket(scopeKey: "all", normalizedQuery: "", resultsByServerId: [:])

    func matches(scopeKey: String, normalizedQuery: String) -> Bool {
        self.scopeKey == scopeKey && self.normalizedQuery == normalizedQuery && !normalizedQuery.isEmpty
    }
}

// MARK: - Global Search View
public struct GlobalSearchView: View {
    @EnvironmentObject private var appState: AppState
    @State private var localQuery: String = ""
    @State private var localFilterChip: String = "全部"
    @State private var localServerScopeId: UUID? = nil
    @State private var snapshot: GlobalSearchSnapshot = .empty
    @State private var remoteBucket: RemoteSearchResultBucket = .empty
    @State private var isSearchingRemote: Bool = false
    @State private var filterTask: Task<Void, Never>? = nil
    @State private var showAllMediaFiles: Bool = false
    @State private var showAllIPTVChannels: Bool = false
    @State private var recommendedItems: [EmbyItem] = []

    private let filterChips = ["全部", "电影", "电视剧", "本地/网络"]
    private let initialListDisplayCap = 30

    public init() {}

    private var trimmedLocalQuery: String {
        localQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedLocalQuery: String {
        trimmedLocalQuery.lowercased()
    }

    private var configuredServers: [EmbyServerConfig] {
        appState.servers.filter {
            !$0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (!appState.hideEncryptedServers || !$0.isEncrypted)
        }
    }

    private var effectiveSelectedServerId: UUID? {
        guard let sid = localServerScopeId,
              configuredServers.contains(where: { $0.id == sid }) else {
            return nil
        }
        return sid
    }

    private var effectiveSelectedServer: EmbyServerConfig? {
        guard let sid = effectiveSelectedServerId else { return nil }
        return configuredServers.first(where: { $0.id == sid })
    }

    private var targetServers: [EmbyServerConfig] {
        if let selected = effectiveSelectedServer {
            return [selected]
        }
        return configuredServers
    }

    private var currentScopeKey: String {
        effectiveSelectedServerId?.uuidString ?? "all"
    }

    private var remoteTaskKey: String {
        let serverIds = targetServers.map { $0.id.uuidString }.joined(separator: ",")
        return "\(currentScopeKey)|\(serverIds)|\(normalizedLocalQuery)"
    }

    private func loadedItems(for server: EmbyServerConfig) -> [EmbyItem] {
        if server.id == appState.activeServer?.id { return appState.allLoadedMediaItems }
        guard let snap = ServerHomeCacheStore.shared.cachedSnapshotInMemory(for: server.id) else { return [] }
        var seen = Set<String>()
        var list: [EmbyItem] = []
        for group in [snap.resumeItems, snap.nextUpItems, snap.favoriteItems] + Array(snap.latestByLibrary.values) {
            for item in group where seen.insert(item.id).inserted { list.append(item) }
        }
        return list
    }

    private func collectLoadedItemsByServerId(for servers: [EmbyServerConfig]) -> [UUID: [EmbyItem]] {
        var result: [UUID: [EmbyItem]] = [:]
        for server in servers {
            let items = loadedItems(for: server)
            if !items.isEmpty { result[server.id] = items }
        }
        return result
    }

    private func refreshRecommendedItems() {
        guard let srv = effectiveSelectedServer ?? appState.activeServer else { recommendedItems = []; return }
        let next = Array(loadedItems(for: srv).prefix(24))
        if recommendedItems != next { recommendedItems = next }
    }

    private func scheduleFilterSnapshot(debounceNanoseconds: UInt64) {
        filterTask?.cancel()
        let q = normalizedLocalQuery
        let chip = localFilterChip
        let scopeKey = currentScopeKey
        let selectedServerId = effectiveSelectedServerId
        let servers = targetServers
        guard !q.isEmpty else {
            snapshot = .empty
            return
        }
        filterTask = Task { @MainActor in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                guard !Task.isCancelled else { return }
            }
            let currentQ = localQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let currentChip = localFilterChip
            let currentScope = currentScopeKey
            guard currentQ == q, currentChip == chip, currentScope == scopeKey, !currentQ.isEmpty else { return }

            let remoteByServer: [UUID: [EmbyItem]] = remoteBucket.matches(scopeKey: currentScope, normalizedQuery: currentQ)
                ? remoteBucket.resultsByServerId
                : [:]
            let loadedByServer: [UUID: [EmbyItem]] = (currentChip == "本地/网络")
                ? [:]
                : collectLoadedItemsByServerId(for: servers)
            let includeLocalAndIPTV = (currentChip == "本地/网络") || (currentChip == "全部" && selectedServerId == nil)
            let files: [LocalOrURLMediaItem] = includeLocalAndIPTV ? appState.urlMediaItems : []
            let channels: [IPTVChannelItem] = includeLocalAndIPTV ? appState.iptvChannels : []

            let computed = await Task.detached(priority: .userInitiated) {
                Self.buildSnapshot(
                    normalizedQuery: currentQ,
                    filterChip: currentChip,
                    scopeKey: currentScope,
                    targetServers: servers,
                    remoteByServerId: remoteByServer,
                    loadedByServerId: loadedByServer,
                    includeLocalAndIPTV: includeLocalAndIPTV,
                    mediaFiles: files,
                    iptvChannels: channels
                )
            }.value

            guard !Task.isCancelled else { return }
            let latestQ = localQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard latestQ == currentQ, localFilterChip == currentChip, currentScopeKey == currentScope else { return }
            self.snapshot = computed
        }
    }

    private nonisolated static func buildSnapshot(
        normalizedQuery q: String,
        filterChip: String,
        scopeKey: String,
        targetServers: [EmbyServerConfig],
        remoteByServerId: [UUID: [EmbyItem]],
        loadedByServerId: [UUID: [EmbyItem]],
        includeLocalAndIPTV: Bool,
        mediaFiles: [LocalOrURLMediaItem],
        iptvChannels: [IPTVChannelItem]
    ) -> GlobalSearchSnapshot {
        guard !q.isEmpty else { return .empty }

        var groups: [ServerSearchResultGroup] = []
        if filterChip != "本地/网络" {
            for server in targetServers {
                let remoteItems = remoteByServerId[server.id] ?? []
                let loadedItems = loadedByServerId[server.id] ?? []
                let localMatches = loadedItems.filter { item in
                    item.name.lowercased().contains(q) ||
                    (item.originalTitle?.lowercased().contains(q) ?? false) ||
                    (item.overview?.lowercased().contains(q) ?? false) ||
                    (item.genres?.contains(where: { $0.lowercased().contains(q) }) ?? false)
                }
                var seen = Set<String>()
                var merged: [EmbyItem] = []
                merged.reserveCapacity(remoteItems.count + localMatches.count)
                for item in remoteItems where seen.insert(item.id).inserted {
                    merged.append(item)
                }
                for item in localMatches where seen.insert(item.id).inserted {
                    merged.append(item)
                }

                let filtered: [EmbyItem]
                if filterChip == "电影" {
                    filtered = merged.filter { $0.type?.lowercased() == "movie" }
                } else if filterChip == "电视剧" {
                    filtered = merged.filter { $0.type?.lowercased() == "series" || $0.type?.lowercased() == "episode" }
                } else {
                    filtered = merged
                }

                if !filtered.isEmpty {
                    groups.append(ServerSearchResultGroup(server: server, items: filtered))
                }
            }
        }

        let matchedFiles: [LocalOrURLMediaItem]
        let matchedChannels: [IPTVChannelItem]
        if includeLocalAndIPTV {
            matchedFiles = mediaFiles.filter {
                $0.name.lowercased().contains(q) || $0.urlString.lowercased().contains(q)
            }
            matchedChannels = iptvChannels.filter {
                $0.name.lowercased().contains(q) || $0.group.lowercased().contains(q)
            }
        } else {
            matchedFiles = []
            matchedChannels = []
        }

        return GlobalSearchSnapshot(
            query: q,
            filterChip: filterChip,
            scopeKey: scopeKey,
            serverGroups: groups,
            mediaFiles: matchedFiles,
            iptvChannels: matchedChannels
        )
    }

    public var body: some View {
        let serverGroups = snapshot.serverGroups
        let matchingMediaFiles = snapshot.mediaFiles
        let matchingChannels = snapshot.iptvChannels
        let totalResultCount = snapshot.totalCount
        let isSnapshotCurrent = (
            snapshot.query == normalizedLocalQuery &&
            snapshot.filterChip == localFilterChip &&
            snapshot.scopeKey == currentScopeKey
        )

        VStack(alignment: .leading, spacing: 0) {
            // Search Top Bar
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    if appState.isSidebarCollapsed {
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { appState.isSidebarCollapsed = false }
                        } label: {
                            DonbyToolbarCircleView(systemName: "sidebar.left")
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .padding(.leading, appState.collapsedSidebarLeadingPadding)
                    }

                    if !configuredServers.isEmpty {
                        SearchServerPickerButton(
                            servers: configuredServers,
                            selectedServerId: effectiveSelectedServerId,
                            isLightMode: appState.isLightMode,
                            accentColor: appState.accentColor,
                            onSelect: { newScopeId in
                                localServerScopeId = newScopeId
                                appState.globalSearchServerScopeId = newScopeId
                            }
                        )
                    }

                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                        TextField(L10n.t("search.placeholder.001", "搜索电影、电视剧、演员、本地视频或 IPTV 频道..."), text: $localQuery)
                            .textFieldStyle(.plain)
                            .donbyFocusEffectDisabled()
                            .font(.system(size: 15))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .onSubmit {
                                appState.globalSearchQuery = localQuery
                                appState.recordSearchHistory(localQuery)
                            }

                        if isSearchingRemote {
                            ProgressView().controlSize(.small)
                        }

                        if !localQuery.isEmpty {
                            Button {
                                filterTask?.cancel()
                                localQuery = ""
                                snapshot = .empty
                                remoteBucket = .empty
                                isSearchingRemote = false
                                appState.globalSearchQuery = ""
                                if !appState.globalSearchRemoteResultsByServerId.isEmpty {
                                    appState.globalSearchRemoteResultsByServerId = [:]
                                }
                                appState.searchStore.globalSearchRemoteScopeKey = ""
                                appState.globalSearchLastFetchedQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.8)
                    )
                }

                // Filter Chips
                HStack(spacing: 8) {
                    ForEach(filterChips, id: \.self) { chip in
                        let isSel = (localFilterChip == chip)
                        Button {
                            localFilterChip = chip
                        } label: {
                            Text(chip == "全部" ? L10n.t("common.all", "全部") : chip == "电影" ? L10n.t("search.chip.movies", "电影") : chip == "电视剧" ? L10n.t("search.chip.series", "电视剧") : L10n.t("search.chip.local_network", "本地/网络"))
                                .font(.system(size: 12, weight: isSel ? .bold : .medium))
                                .foregroundStyle(isSel ? appState.accentTextColor : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(isSel ? appState.accentColor : (appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06)))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    if !trimmedLocalQuery.isEmpty && isSnapshotCurrent {
                        Text(L10n.f("search.label.002", "共找到 %@ 条结果", "\(totalResultCount)"))
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 16)

            Divider().opacity(appState.isLightMode ? 0.35 : 0.12)

            ScrollView {
                if trimmedLocalQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 24) {
                        if !appState.searchHistory.isEmpty {
                            searchHistorySection
                        }
                        recommendedDiscoverSection
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                } else if totalResultCount == 0 && !isSearchingRemote && isSnapshotCurrent {
                    emptySearchPlaceholder
                } else {
                    VStack(alignment: .leading, spacing: 24) {
                        if !serverGroups.isEmpty {
                            DonbyDownloadStatusObserver(store: appState.downloadStatusStore) { statusIndex in
                                VStack(alignment: .leading, spacing: 24) {
                                    ForEach(serverGroups) { group in
                                        let appearance = appState.cardAppearance(for: group.server, downloadStatusIndex: statusIndex)
                                        VStack(alignment: .leading, spacing: 14) {
                                            SearchServerSectionHeader(
                                                server: group.server,
                                                disambiguationSubtitle: group.server.disambiguationSubtitle(in: configuredServers),
                                                count: group.items.count,
                                                isLightMode: appState.isLightMode,
                                                accentColor: appState.accentColor
                                            )

                                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                                                ForEach(group.items) { item in
                                                    PosterCardView(
                                                        item: item,
                                                        width: 150,
                                                        appearance: appearance,
                                                        onSelect: {
                                                            appState.globalSearchQuery = localQuery
                                                            appState.globalSearchServerScopeId = localServerScopeId
                                                            appState.recordSearchHistory(localQuery)
                                                            appState.openDetail(for: item, serverId: group.server.id)
                                                        },
                                                        onPlay: {
                                                            appState.globalSearchQuery = localQuery
                                                            appState.globalSearchServerScopeId = localServerScopeId
                                                            appState.recordSearchHistory(localQuery)
                                                            let targetServer = group.server
                                                            Task { await appState.startPlayback(item: item, serverOverride: targetServer) }
                                                        }
                                                    )
                                                    .equatable()
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if !matchingMediaFiles.isEmpty {
                            SearchLocalFilesSection(
                                files: matchingMediaFiles,
                                showAll: $showAllMediaFiles,
                                initialCap: initialListDisplayCap,
                                isLightMode: appState.isLightMode,
                                accentColor: appState.accentColor,
                                accentTextColor: appState.accentTextColor,
                                onPlay: { file in
                                    appState.globalSearchQuery = localQuery
                                    appState.recordSearchHistory(localQuery)
                                    if let url = URL(string: file.urlString) {
                                        appState.playDirectURL(url: url, title: file.name)
                                    }
                                }
                            )
                        }

                        if !matchingChannels.isEmpty {
                            SearchIPTVChannelsSection(
                                channels: matchingChannels,
                                showAll: $showAllIPTVChannels,
                                initialCap: initialListDisplayCap,
                                isLightMode: appState.isLightMode,
                                accentColor: appState.accentColor,
                                accentTextColor: appState.accentTextColor,
                                onPlay: { ch in
                                    appState.globalSearchQuery = localQuery
                                    appState.recordSearchHistory(localQuery)
                                    if let url = URL(string: ch.urlString) {
                                        appState.playDirectURL(url: url, title: ch.name)
                                    }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                }
            }
        }
        .background(DonbyGlassPalette.canvas(for: appState.surfaceStyle))
        .onAppear {
            if localQuery != appState.globalSearchQuery {
                localQuery = appState.globalSearchQuery
            }
            if localFilterChip != appState.globalSearchFilterChip {
                localFilterChip = appState.globalSearchFilterChip
            }
            if localServerScopeId != appState.globalSearchServerScopeId {
                localServerScopeId = appState.globalSearchServerScopeId
            }
            let normalized = normalizedLocalQuery
            let scopeKey = currentScopeKey
            if !normalized.isEmpty,
               appState.searchStore.globalSearchRemoteScopeKey == scopeKey,
               appState.globalSearchLastFetchedQuery.lowercased() == normalized,
               !appState.globalSearchRemoteResultsByServerId.isEmpty {
                remoteBucket = RemoteSearchResultBucket(
                    scopeKey: scopeKey,
                    normalizedQuery: normalized,
                    resultsByServerId: appState.globalSearchRemoteResultsByServerId
                )
            } else if !remoteBucket.matches(scopeKey: scopeKey, normalizedQuery: normalized) {
                remoteBucket = .empty
            }
            if !normalized.isEmpty {
                scheduleFilterSnapshot(debounceNanoseconds: 0)
            }
            refreshRecommendedItems()
        }
        .onDisappear {
            filterTask?.cancel()
            filterTask = nil
            if appState.globalSearchQuery != localQuery {
                appState.globalSearchQuery = localQuery
            }
            if appState.globalSearchFilterChip != localFilterChip {
                appState.globalSearchFilterChip = localFilterChip
            }
            if appState.globalSearchServerScopeId != localServerScopeId {
                appState.globalSearchServerScopeId = localServerScopeId
            }
        }
        .onReceive(appState.searchStore.$globalSearchQuery) { newValue in
            if newValue != localQuery { localQuery = newValue }
        }
        .onReceive(appState.searchStore.$globalSearchRemoteResultsByServerId) { newResults in
            let scopeKey = currentScopeKey
            guard !normalizedLocalQuery.isEmpty,
                  appState.searchStore.globalSearchRemoteScopeKey == scopeKey,
                  appState.globalSearchLastFetchedQuery.lowercased() == normalizedLocalQuery,
                  remoteBucket.resultsByServerId != newResults else { return }
            remoteBucket = RemoteSearchResultBucket(
                scopeKey: scopeKey,
                normalizedQuery: normalizedLocalQuery,
                resultsByServerId: newResults
            )
            scheduleFilterSnapshot(debounceNanoseconds: 0)
        }
        .donbyOnChange(of: localQuery) { _ in
            showAllMediaFiles = false
            showAllIPTVChannels = false
            let normalized = normalizedLocalQuery
            let scopeKey = currentScopeKey
            if !remoteBucket.matches(scopeKey: scopeKey, normalizedQuery: normalized) {
                remoteBucket = .empty
                if !appState.globalSearchRemoteResultsByServerId.isEmpty {
                    appState.globalSearchRemoteResultsByServerId = [:]
                }
                appState.searchStore.globalSearchRemoteScopeKey = ""
                appState.globalSearchLastFetchedQuery = ""
            }
            if normalized.isEmpty {
                filterTask?.cancel()
                snapshot = .empty
                isSearchingRemote = false
            } else {
                scheduleFilterSnapshot(debounceNanoseconds: 150_000_000)
            }
        }
        .donbyOnChange(of: localFilterChip) { _ in
            scheduleFilterSnapshot(debounceNanoseconds: 0)
        }
        .donbyOnChange(of: localServerScopeId) { _ in
            let normalized = normalizedLocalQuery
            let scopeKey = currentScopeKey
            if !remoteBucket.matches(scopeKey: scopeKey, normalizedQuery: normalized) {
                remoteBucket = .empty
                if !appState.globalSearchRemoteResultsByServerId.isEmpty {
                    appState.globalSearchRemoteResultsByServerId = [:]
                }
                appState.searchStore.globalSearchRemoteScopeKey = ""
                appState.globalSearchLastFetchedQuery = ""
            }
            if !normalized.isEmpty {
                scheduleFilterSnapshot(debounceNanoseconds: 0)
            }
            refreshRecommendedItems()
        }
        .donbyOnChange(of: appState.activeServerId) { _ in refreshRecommendedItems() }
        .donbyOnChange(of: appState.homeRevision) { _ in refreshRecommendedItems() }
        .task(id: remoteTaskKey) {
            let trimmed = trimmedLocalQuery
            let normalized = trimmed.lowercased()
            let scopeKey = currentScopeKey
            let servers = targetServers
            guard !normalized.isEmpty, !servers.isEmpty else {
                remoteBucket = .empty
                if !appState.globalSearchRemoteResultsByServerId.isEmpty {
                    appState.globalSearchRemoteResultsByServerId = [:]
                }
                appState.searchStore.globalSearchRemoteScopeKey = ""
                appState.globalSearchLastFetchedQuery = ""
                isSearchingRemote = false
                return
            }
            if remoteBucket.matches(scopeKey: scopeKey, normalizedQuery: normalized) {
                isSearchingRemote = false
                return
            }
            remoteBucket = .empty
            if !appState.globalSearchRemoteResultsByServerId.isEmpty {
                appState.globalSearchRemoteResultsByServerId = [:]
            }
            appState.searchStore.globalSearchRemoteScopeKey = ""
            appState.globalSearchLastFetchedQuery = ""
            isSearchingRemote = true
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }

            let resultsByServerId = await withTaskGroup(of: (UUID, [EmbyItem]).self) { group in
                for server in servers {
                    let serverLabel = server.disambiguatedDisplayTitle(in: servers)
                    group.addTask {
                        func runRemoteSearch() async throws -> [EmbyItem] {
                            if let ext = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
                                return try await ext.search(server: server, query: trimmed, limit: 48).items
                            }
                            let resp = try await EmbyClient.shared.fetchItems(
                                server: server,
                                includeItemTypes: "Movie,Series,Video,BoxSet",
                                searchTerm: trimmed,
                                limit: 48
                            )
                            return resp.items
                        }

                        let items: [EmbyItem]
                        do {
                            items = try await runRemoteSearch()
                        } catch let err as EmbyClientError {
                            if case .httpStatus(429, _) = err {
                                try? await Task.sleep(nanoseconds: 600_000_000)
                                do {
                                    items = try await runRemoteSearch()
                                } catch {
                                    DonbyLogger.shared.log(
                                        "全局搜索重试仍失败 [\(serverLabel)]: \(error.localizedDescription)",
                                        level: .warning,
                                        subsystem: "Search"
                                    )
                                    items = []
                                }
                            } else {
                                DonbyLogger.shared.log(
                                    "全局搜索失败 [\(serverLabel)]: \(err.localizedDescription)",
                                    level: .warning,
                                    subsystem: "Search"
                                )
                                items = []
                            }
                        } catch {
                            if !(error is CancellationError) {
                                DonbyLogger.shared.log(
                                    "全局搜索失败 [\(serverLabel)]: \(error.localizedDescription)",
                                    level: .warning,
                                    subsystem: "Search"
                                )
                            }
                            items = []
                        }
                        return (server.id, items)
                    }
                }
                var dict: [UUID: [EmbyItem]] = [:]
                for await (serverId, items) in group {
                    dict[serverId] = items
                }
                return dict
            }

            guard !Task.isCancelled,
                  currentScopeKey == scopeKey,
                  normalizedLocalQuery == normalized else {
                return
            }

            remoteBucket = RemoteSearchResultBucket(
                scopeKey: scopeKey,
                normalizedQuery: normalized,
                resultsByServerId: resultsByServerId
            )
            appState.globalSearchRemoteResultsByServerId = resultsByServerId
            appState.searchStore.globalSearchRemoteScopeKey = scopeKey
            appState.globalSearchLastFetchedQuery = normalized
            isSearchingRemote = false
            scheduleFilterSnapshot(debounceNanoseconds: 0)
        }
    }

    private var searchHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Text(L10n.t("search.label.003", "搜索历史"))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                }
                Spacer()
                Button(L10n.t("search.action.004", "清空")) {
                    appState.clearSearchHistory()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            SearchHistoryFlowGrid(
                items: appState.searchHistory,
                isLightMode: appState.isLightMode,
                onSelect: { term in
                    localQuery = term
                    appState.globalSearchQuery = term
                    appState.recordSearchHistory(term)
                },
                onDelete: { term in
                    appState.removeSearchHistoryItem(term)
                }
            )
        }
    }

    private var recommendedDiscoverSection: some View {
        let displayServer = effectiveSelectedServer ?? appState.activeServer
        let items = recommendedItems

        return Group {
            if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 36))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.6))
                    Text(L10n.t("search.label.005", "搜索 Emby / Jellyfin 媒体库、本地视频或直播频道"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text(L10n.t("search.label.006", "配置并连接服务器后，可在此实时检索影片"))
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 52)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        Text(L10n.t("search.label.007", "近期更新与推荐"))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        if let srv = displayServer {
                            Text(srv.disambiguatedDisplayTitle(in: configuredServers))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                                .clipShape(Capsule())
                        }
                    }
                    DonbyDownloadStatusObserver(store: appState.downloadStatusStore) { statusIndex in
                        let appearance = appState.cardAppearance(for: displayServer, downloadStatusIndex: statusIndex)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                            ForEach(items) { item in
                                PosterCardView(
                                    item: item,
                                    width: 150,
                                    appearance: appearance,
                                    onSelect: {
                                        appState.openDetail(for: item, serverId: displayServer?.id)
                                    },
                                    onPlay: {
                                        Task { await appState.startPlayback(item: item, serverOverride: displayServer) }
                                    }
                                )
                                .equatable()
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptySearchPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 40))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.6))
            Text(L10n.f("search.label.008", "未找到与 “%@” 相关的结果", "\(trimmedLocalQuery)"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Text(L10n.t("search.label.009", "请尝试更换搜索关键词，或检查名称拼写"))
                .font(.system(size: 12))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}
