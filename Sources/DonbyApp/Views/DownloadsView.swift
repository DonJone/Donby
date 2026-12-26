import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

public struct DownloadsView: View {
    @EnvironmentObject private var appState: AppState

    @State private var scope: DownloadsScope = .library
    @State private var selectedSeriesGroupId: String? = nil
    @State private var seriesSearchQuery: String = ""
    @State private var collapsedSeriesQueueKeys: Set<String> = []

    @State private var entriesSnapshot: [DownloadEntry] = DonbyDownloadManager.shared.entries
    @State private var entriesByItemId: [String: DownloadEntry] = Self.buildEntriesByItemId(DonbyDownloadManager.shared.entries)
    @State private var watchProgressById: [String: Double] = [:]
    @State private var watchedItemIds: Set<String> = []
    @State private var structuralKeys: [DownloadEntryStructuralKey] = DonbyDownloadManager.shared.entries.map(DownloadEntryStructuralKey.init)
    @State private var missingAssetKeys: Set<String> = DonbyDownloadManager.shared.missingLocalFileAssetKeys
    @State private var libraryScanToken: DownloadLibraryScanToken = DownloadLibraryScanToken(
        statusRevision: DonbyDownloadManager.shared.statusIndex.revision,
        entryCount: DonbyDownloadManager.shared.entries.count
    )

    @State private var scanTask: Task<Void, Never>? = nil
    @State private var activeScanId: UUID = UUID()
    @State private var isMigrating: Bool = false
    @State private var needsPostMigrationScan: Bool = false
    @State private var isRefreshing: Bool = false
    @State private var hasCompletedInitialScan: Bool = false
    @State private var isClearingCache: Bool = false

    @State private var unpinnedCacheBytes: Int64 = 0
    @State private var cachedAssets: [CachedMediaSummary] = []
    @State private var offlineLibraryGroups: [OfflineLibraryGroup] = []
    @State private var displayedGroups: [OfflineLibraryGroup] = []

    @State private var queueFilter: DownloadsQueueFilter = .all
    @State private var searchQuery: String = ""
    @State private var sortField: OfflineLibrarySortField = .title
    @State private var sortAscending: Bool = true
    @State private var pendingConfirmation: PendingDownloadsConfirmation? = nil

    private enum DownloadsScope: String, CaseIterable, Hashable {
        case library = "已下载"
        case queue = "传输队列"
        case cache = "播放缓存"
        var localizedTitle: String { L10n.t("downloads.scope.\(self)", rawValue) }
    }

    private enum OfflineLibrarySortField: String, CaseIterable, Hashable {
        case title = "名称", kind = "类型", size = "容量"
        var localizedTitle: String { L10n.t("downloads.sort.\(self)", rawValue) }
    }

    private enum PendingDownloadsConfirmation: Identifiable {
        case deleteEntryWithFile(DownloadEntry)
        case deleteOfflineGroup(OfflineLibraryGroup)
        case deleteOfflineEpisode(episode: EmbyItem, group: OfflineLibraryGroup)
        case clearAllUnpinnedCache

        var id: String {
            switch self {
            case .deleteEntryWithFile(let e): return "entry:\(e.assetKey)"
            case .deleteOfflineGroup(let g): return "group:\(g.id)"
            case .deleteOfflineEpisode(let ep, let g): return "ep:\(g.id):\(ep.id)"
            case .clearAllUnpinnedCache: return "clear-cache"
            }
        }
    }

    public init() {}

    private var visibleQueueEntries: [DownloadEntry] {
        entriesSnapshot.filter { !$0.isHiddenFromQueue }
    }

    private var queueAttentionCount: Int {
        visibleQueueEntries.filter { $0.status == .downloading || $0.status == .queued || $0.status == .paused || $0.status == .failed }.count
    }

    private var hasActiveOrAttentionEntries: Bool {
        visibleQueueEntries.contains { $0.status == .downloading || $0.status == .queued || $0.status == .failed }
    }

    private var groupedQueueItems: [DownloadsQueueDisplayItem] {
        DownloadsQueueDisplayItem.build(entries: visibleQueueEntries, filter: queueFilter, searchQuery: searchQuery)
    }

    private var filteredCachedAssets: [CachedMediaSummary] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return cachedAssets }
        return cachedAssets.filter { asset in
            let srvName = appState.servers.first(where: { $0.id == asset.serverId })?.name ?? ""
            return asset.displayTitle.lowercased().contains(q)
                || (asset.subtitle?.lowercased().contains(q) ?? false)
                || srvName.lowercased().contains(q)
        }
    }

    private var selectedSeriesGroup: OfflineLibraryGroup? {
        guard scope == .library, let sid = selectedSeriesGroupId else { return nil }
        return offlineLibraryGroups.first(where: { $0.id == sid })
    }

    private static func buildEntriesByItemId(_ entries: [DownloadEntry]) -> [String: DownloadEntry] {
        Dictionary(entries.map { ($0.itemId, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func syncWatchSnapshots(from history: [WatchRecordItem]) {
        var progressById: [String: Double] = [:]
        var watchedIds: Set<String> = []
        for rec in history {
            if let eid = rec.embyItemId, !eid.isEmpty {
                if progressById[eid] == nil { progressById[eid] = rec.progressRatio }
                if rec.progressRatio >= 0.90 { watchedIds.insert(eid) }
            }
        }
        if watchProgressById != progressById { watchProgressById = progressById }
        if watchedItemIds != watchedIds { watchedItemIds = watchedIds }
    }

    public var body: some View {
        let snapshots = (progressById: watchProgressById, watchedIds: watchedItemIds)
        VStack(alignment: .leading, spacing: 0) {
            if let seriesGroup = selectedSeriesGroup {
                DownloadsSeriesBreadcrumbHeader(
                    group: seriesGroup,
                    isRefreshing: isRefreshing,
                    searchQuery: $seriesSearchQuery,
                    onBack: { withAnimation(.easeOut(duration: 0.16)) { selectedSeriesGroupId = nil } },
                    onRefresh: { scheduleRefreshDiskUsage(runMigration: true, debounceNanoseconds: 0) },
                    onOpenDetail: { appState.openDetail(for: seriesGroup.displayItem, serverId: seriesGroup.serverId, preferOfflineFocus: true) },
                    onRevealInFinder: { revealURLInFinder(seriesGroup.folderURL) }
                )

                DownloadsSeriesDetailView(
                    group: seriesGroup,
                    server: serverForGroup(seriesGroup),
                    entriesByItemId: entriesByItemId,
                    watchProgressByItemId: snapshots.progressById,
                    watchedItemIds: snapshots.watchedIds,
                    searchQuery: $seriesSearchQuery,
                    onPlayEpisode: { ep, fromBeginning in appState.playOfflineMediaItem(ep, in: seriesGroup, fromBeginning: fromBeginning) },
                    onOpenOnlineDetail: { ep in appState.openDetail(for: ep, serverId: seriesGroup.serverId, preferOfflineFocus: true) },
                    onRevealEpisodeInFinder: { ep in
                        if let path = entriesByItemId[ep.id]?.localVideoFilePath ?? ep.mediaSources?.first?.path {
                            revealFilePathInFinder(path)
                        } else {
                            revealURLInFinder(seriesGroup.folderURL)
                        }
                    },
                    onDeleteEpisode: { ep in pendingConfirmation = .deleteOfflineEpisode(episode: ep, group: seriesGroup) },
                    onDeleteSeries: { pendingConfirmation = .deleteOfflineGroup(seriesGroup) }
                )
            } else {
                mainHeaderBar

                switch scope {
                case .library: libraryBody(snapshots: snapshots)
                case .queue: queueBody
                case .cache: cacheBody
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DonbyGlassPalette.canvas(for: appState.surfaceStyle))
        .onAppear {
            syncStructuralState(from: DonbyDownloadManager.shared.entries, statusIndex: appState.downloadStatusStore.statusIndex)
            syncWatchSnapshots(from: appState.watchHistoryStore.watchHistory)
            missingAssetKeys = DonbyDownloadManager.shared.missingLocalFileAssetKeys
            scheduleRefreshDiskUsage(runMigration: true, debounceNanoseconds: 0)
        }
        .onDisappear { scanTask?.cancel(); scanTask = nil }
        .onReceive(DonbyDownloadManager.shared.$entries) { syncStructuralState(from: $0, statusIndex: nil) }
        .onReceive(appState.watchHistoryStore.$watchHistory) { syncWatchSnapshots(from: $0) }
        .onReceive(DonbyDownloadManager.shared.$missingLocalFileAssetKeys) { latestMissing in
            if missingAssetKeys != latestMissing { missingAssetKeys = latestMissing }
        }
        .onReceive(appState.downloadStatusStore.$statusIndex) { latestIndex in
            if libraryScanToken.statusRevision != latestIndex.revision { libraryScanToken.statusRevision = latestIndex.revision }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 120_000_000)
        }
        .donbyOnChange(of: libraryScanToken) { _ in scheduleRefreshDiskUsage(runMigration: false) }
        .donbyOnChange(of: scope) { if $0 != .library { selectedSeriesGroupId = nil } }
        .donbyOnChange(of: selectedSeriesGroupId) { _ in seriesSearchQuery = "" }
        .donbyOnChange(of: searchQuery) { _ in recomputeDisplayedGroups() }
        .donbyOnChange(of: sortField) { _ in recomputeDisplayedGroups() }
        .donbyOnChange(of: sortAscending) { _ in recomputeDisplayedGroups() }
        .alert(item: $pendingConfirmation) { confirmationAlert(for: $0) }
    }

    // MARK: - 54pt Header

    private var mainHeaderBar: some View {
        HStack(spacing: 8) {
            if appState.isSidebarCollapsed {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { appState.isSidebarCollapsed = false }
                } label: { DonbyToolbarCircleView(systemName: "sidebar.left") }
                .buttonStyle(.plain).contentShape(Circle()).focusable(false)
                .padding(.leading, appState.collapsedSidebarLeadingPadding)
            }

            Text(L10n.t("downloads.label.001", "下载"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .fixedSize()

            DonbySegmentedControl(
                options: DownloadsScope.allCases,
                selection: $scope,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                fontSize: 11.5, horizontalPadding: 9, verticalPadding: 5,
                title: { $0 == .queue && queueAttentionCount > 0 ? L10n.f("downloads.text.002", "传输队列 (%@)", "\(queueAttentionCount)") : $0.localizedTitle }
            )
            .monospacedDigit()
            .fixedSize()

            Spacer(minLength: 4)
            DonbySearchPillField(placeholder: L10n.t("common.search", "搜索"), text: $searchQuery, width: 165)

            HStack(spacing: 6) {
                if scope == .library {
                    DownloadsDetachedMenuButton(tooltip: L10n.t("downloads.text.003", "排序方式"), width: 32, height: 32, isLightMode: appState.isLightMode) { hovered in
                        let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                        SortArrowsVectorIcon(size: 14.5, color: col)
                    } menuContent: {
                        ForEach(OfflineLibrarySortField.allCases, id: \.self) { field in
                            Button { sortField = field } label: {
                                if sortField == field { Label(L10n.f("downloads.label.004", "按%@排序", field.localizedTitle), systemImage: "checkmark") }
                                else { Text(L10n.f("downloads.label.004", "按%@排序", field.localizedTitle)) }
                            }
                        }
                        Divider()
                        Button { sortAscending.toggle() } label: {
                            if sortAscending { Label(L10n.t("downloads.label.005", "升序排列"), systemImage: "checkmark") } else { Text(L10n.t("downloads.label.005", "升序排列")) }
                        }
                    }
                }

                ToolbarVectorButton(tooltip: L10n.t("downloads.text.006", "刷新离线库与存储状态"), action: { scheduleRefreshDiskUsage(runMigration: true, debounceNanoseconds: 0) }) { hovered in
                    let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                    RefreshVectorIcon(size: 14.5, color: col, isSpinning: isRefreshing)
                }

                ToolbarVectorButton(tooltip: L10n.t("downloads.text.007", "在访达中显示离线目录"), action: {
                    DonbyOfflineLibraryStorage.ensureRootDirectories()
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: DonbyOfflineLibraryStorage.moviesDonbyRootURL.path)
                }) { hovered in
                    let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                    FinderRevealVectorIcon(size: 14.5, color: col)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: 54)
        .background(DonbyGlassPalette.canvas(for: appState.surfaceStyle))
        .overlay(Rectangle().fill(DonbyGlassPalette.separator(for: appState.surfaceStyle)).frame(height: 0.6), alignment: .bottom)
    }

    // MARK: - Scope 1: Offline Library

    @ViewBuilder
    private func libraryBody(snapshots: (progressById: [String: Double], watchedIds: Set<String>)) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasActiveOrAttentionEntries {
                CompactActiveTransferStripView(
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    onPause: { DonbyDownloadManager.shared.pauseDownload(assetKey: $0) },
                    onResume: { DonbyDownloadManager.shared.resumeDownload(assetKey: $0.assetKey, connectionBudgetPerTask: downloadBudget(for: $0.serverId)) },
                    onOpenQueue: { withAnimation(.easeOut(duration: 0.16)) { scope = .queue } }
                )
            }

            if !hasCompletedInitialScan && displayedGroups.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView()
                    Text(L10n.t("downloads.label.008", "正在扫描离线媒体")).font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayedGroups.isEmpty {
                let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                DownloadsEmptyStateView(
                    title: hasQuery ? L10n.t("downloads.text.010", "未找到匹配的离线影视") : L10n.t("downloads.text.009", "暂无离线影视"),
                    subtitle: hasQuery ? L10n.t("downloads.text.012", "尝试更换搜索关键词") : L10n.t("downloads.text.011", "在详情页点击下载后将在此显示"),
                    buttonTitle: hasQuery ? L10n.t("downloads.text.014", "清空搜索") : (!visibleQueueEntries.isEmpty ? L10n.f("downloads.text.013", "查看传输队列 (%@)", "\(visibleQueueEntries.count)") : nil),
                    isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor
                ) {
                    if hasQuery { searchQuery = "" } else { withAnimation(.easeOut(duration: 0.16)) { scope = .queue } }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        let totalBytes = displayedGroups.reduce(Int64(0)) { $0 + $1.totalSizeBytes }
                        Text(L10n.f("downloads.label.015", "%1$@ 部 · %2$@", "\(displayedGroups.count)", "\(DownloadRowByteFormatter.string(from: totalBytes))"))
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 152, maximum: 184), spacing: 18)], spacing: 20) {
                            ForEach(displayedGroups) { group in
                                OfflineLibraryGroupCard(
                                    group: group,
                                    server: serverForGroup(group),
                                    isWatched: isGroupWatched(group, watchedIds: snapshots.watchedIds),
                                    progressFraction: groupProgress(group, progressById: snapshots.progressById),
                                    isLightMode: appState.isLightMode, accentColor: appState.accentColor, overlayAccentColor: appState.overlayAccentColor,
                                    onOpen: {
                                        if group.isSeries { withAnimation(.easeOut(duration: 0.16)) { selectedSeriesGroupId = group.id } }
                                        else { appState.playOfflineMediaItem(group.displayItem, in: group, fromBeginning: false) }
                                    },
                                    onPlay: { appState.playOfflineMediaItem(group.displayItem, in: group, fromBeginning: false) },
                                    onPlayFromBeginning: { appState.playOfflineMediaItem(group.displayItem, in: group, fromBeginning: true) },
                                    onOpenDetail: { appState.openDetail(for: group.displayItem, serverId: group.serverId, preferOfflineFocus: true) },
                                    onRevealInFinder: { revealURLInFinder(group.folderURL) },
                                    onDelete: { pendingConfirmation = .deleteOfflineGroup(group) }
                                )
                                .equatable()
                            }
                        }
                    }
                    .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 28)
                }
            }
        }
    }

    // MARK: - Scope 2: Transfer Queue

    private var queueBody: some View {
        let activeCount = visibleQueueEntries.filter { $0.status == .downloading || $0.status == .queued }.count
        let pausedCount = visibleQueueEntries.filter { $0.status == .paused }.count
        let failedCount = visibleQueueEntries.filter { $0.status == .failed }.count
        let completedCount = visibleQueueEntries.filter { $0.status == .completed }.count
        let items = groupedQueueItems

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                DonbySegmentedControl(
                    options: DownloadsQueueFilter.allCases,
                    selection: $queueFilter,
                    isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor,
                    fontSize: 12, horizontalPadding: 10, verticalPadding: 4.5,
                    title: { $0.localizedTitle }
                )

                Spacer(minLength: 8)

                if activeCount > 0 {
                    queuePillButton(title: L10n.t("downloads.title.016", "全部暂停"), isPrimary: false) { DonbyDownloadManager.shared.pauseAllDownloads() }
                }
                if pausedCount > 0 {
                    queuePillButton(title: L10n.t("downloads.title.017", "全部继续"), isPrimary: true) { DonbyDownloadManager.shared.resumeAllDownloads { downloadBudget(for: $0) } }
                }
                if failedCount > 0 {
                    queuePillButton(title: L10n.t("downloads.title.018", "重试失败"), isPrimary: true) { DonbyDownloadManager.shared.retryAllFailedDownloads { downloadBudget(for: $0) } }
                }
                if completedCount > 0 || failedCount > 0 {
                    DownloadsDetachedMenuButton(tooltip: L10n.t("downloads.text.019", "批量清理记录"), width: 30, height: 26, isLightMode: appState.isLightMode) { hovered in
                        let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                        MoreDotsVectorIcon(size: 14, color: col)
                    } menuContent: {
                        Button(L10n.t("downloads.action.020", "清理已完成记录")) { DonbyDownloadManager.shared.clearCompletedDownloads(deleteFiles: false) }.disabled(completedCount == 0)
                        Button(L10n.t("downloads.action.021", "清理失败记录")) { DonbyDownloadManager.shared.clearFailedDownloads() }.disabled(failedCount == 0)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 10)

            if items.isEmpty {
                let isFiltered = queueFilter != .all || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                DownloadsEmptyStateView(
                    title: isFiltered ? L10n.t("downloads.text.023", "暂无符合条件的任务") : L10n.t("downloads.text.022", "暂无下载任务"),
                    subtitle: isFiltered ? L10n.t("downloads.text.024", "尝试切换筛选状态或清空搜索") : L10n.t("downloads.text.011", "在详情页点击下载后将在此显示"),
                    buttonTitle: isFiltered ? L10n.t("downloads.text.025", "查看全部任务") : nil,
                    isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor
                ) { queueFilter = .all; searchQuery = "" }
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(items) { item in
                            switch item {
                            case .single(let entry): entryRow(for: entry)
                            case .seriesGroup(let key, let title, let eps): seriesQueueSection(key: key, title: title, entries: eps)
                            }
                        }
                    }
                    .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 28)
                }
            }
        }
    }

    @ViewBuilder
    private func seriesQueueSection(key: String, title: String, entries: [DownloadEntry]) -> some View {
        let isCollapsed = collapsedSeriesQueueKeys.contains(key)
        let totalBytes = entries.reduce(Int64(0)) { $0 + max($1.totalBytes, $1.downloadedBytes) }
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    if isCollapsed { collapsedSeriesQueueKeys.remove(key) } else { collapsedSeriesQueueKeys.insert(key) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .frame(width: 14)
                    Text(title).font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode)).lineLimit(1)
                    let sizeSuffix = totalBytes > 0 ? " · \(DownloadRowByteFormatter.string(from: totalBytes))" : ""
                    Text(L10n.f("downloads.label.026", "%1$@ 集%2$@", "\(entries.count)", "\(sizeSuffix)")).font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Spacer()
                }
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isCollapsed { ForEach(entries) { entryRow(for: $0) } }
        }
        .padding(.top, 4)
    }

    private func entryRow(for entry: DownloadEntry) -> some View {
        let isMissing = missingAssetKeys.contains(entry.assetKey)
        return DownloadEntryRowCard(
            entry: entry, server: appState.servers.first(where: { $0.id == entry.serverId }), isMissingLocalFile: isMissing,
            isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor,
            onOpenDetail: { appState.openDetail(for: entry.hydratedItemSnapshot, serverId: entry.serverId, preferOfflineFocus: true) },
            onPlayOffline: { appState.playOfflineDownload(entry, fromBeginning: false) },
            onPlayFromBeginning: { appState.playOfflineDownload(entry, fromBeginning: true) },
            onRevealInFinder: {
                if let path = entry.localVideoFilePath ?? entry.localFolderPath { revealFilePathInFinder(path) }
                else { revealURLInFinder(DonbyOfflineLibraryStorage.moviesDonbyRootURL) }
            },
            onPause: { DonbyDownloadManager.shared.pauseDownload(assetKey: entry.assetKey) },
            onResume: { DonbyDownloadManager.shared.resumeDownload(assetKey: entry.assetKey, connectionBudgetPerTask: downloadBudget(for: entry.serverId)) },
            onRedownload: { Task { await appState.redownloadEntry(entry) } },
            onPromoteToManual: { DonbyDownloadManager.shared.promoteToManualDownload(assetKey: entry.assetKey) },
            onRemoveRecordOnly: {
                DonbyDownloadManager.shared.removeDownload(assetKey: entry.assetKey, deleteCachedData: false)
                scheduleRefreshDiskUsage(runMigration: false)
            },
            onRequestDelete: {
                if entry.status == .completed && !isMissing { pendingConfirmation = .deleteEntryWithFile(entry) }
                else {
                    DonbyDownloadManager.shared.removeDownload(assetKey: entry.assetKey, deleteCachedData: true)
                    scheduleRefreshDiskUsage(runMigration: false)
                }
            }
        )
        .equatable()
    }

    // MARK: - Scope 3: Streaming Cache

    private var cacheBody: some View {
        let filtered = filteredCachedAssets
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(L10n.f("downloads.label.027", "已缓存 %1$@ / 上限 %2$@ MB", "\(DownloadRowByteFormatter.string(from: unpinnedCacheBytes))", "\(appState.turboDiskCacheMB)"))
                    .font(.system(size: 12.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Spacer()
                Button { pendingConfirmation = .clearAllUnpinnedCache } label: {
                    Text(L10n.t("downloads.label.028", "清理临时缓存")).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 26)
                        .donbyLiquidGlassCapsule().contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled((unpinnedCacheBytes == 0 && cachedAssets.isEmpty) || isClearingCache)
                .opacity((unpinnedCacheBytes == 0 && cachedAssets.isEmpty) || isClearingCache ? 0.5 : 1.0)
            }
            .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 10)

            if filtered.isEmpty {
                let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                DownloadsEmptyStateView(
                    title: hasQuery ? L10n.t("downloads.text.030", "未找到匹配的播放缓存") : L10n.t("downloads.text.029", "暂无播放缓存"),
                    subtitle: hasQuery ? L10n.t("downloads.text.012", "尝试更换搜索关键词") : L10n.t("downloads.text.031", "在线观看时写入的临时分片会显示在此处"),
                    buttonTitle: hasQuery ? L10n.t("downloads.text.014", "清空搜索") : nil,
                    isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor
                ) { searchQuery = "" }
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filtered) { cached in
                            CachedAssetRowCard(
                                summary: cached, server: appState.servers.first(where: { $0.id == cached.serverId }),
                                isLightMode: appState.isLightMode, accentColor: appState.accentColor, accentTextColor: appState.accentTextColor,
                                onPlay: { playCachedSummary(cached) },
                                onPromoteToOffline: {
                                    Task {
                                        await appState.promoteCachedAssetToOffline(cached)
                                        scheduleRefreshDiskUsage(runMigration: false)
                                    }
                                },
                                onRemoveCache: {
                                    let assetKey = cached.assetKey
                                    Task {
                                        await Task.detached(priority: .utility) {
                                            DonbyTurboCacheEngine.shared.removeAsset(assetKey: assetKey, forceIncludePinned: false)
                                        }.value
                                        scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
                                    }
                                }
                            )
                            .equatable()
                        }
                    }
                    .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 28)
                }
            }
        }
    }

    // MARK: - Helpers & Async Refresh

    private func queuePillButton(title: String, isPrimary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isPrimary ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 12).padding(.vertical, 5.5).frame(minHeight: 26)
                .background(isPrimary ? appState.accentColor : Color.clear).clipShape(Capsule())
                .overlay { if !isPrimary { Capsule().strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.7) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func confirmationAlert(for action: PendingDownloadsConfirmation) -> Alert {
        switch action {
        case .deleteEntryWithFile(let entry):
            return Alert(
                title: Text(L10n.t("downloads.label.032", "删除离线文件")),
                message: Text(L10n.f("downloads.label.033", "确定删除「%@」的本地视频与离线记录吗？此操作不可撤销。", "\(entry.title)")),
                primaryButton: .destructive(Text(L10n.t("common.delete", "删除"))) {
                    DonbyDownloadManager.shared.removeDownload(assetKey: entry.assetKey, deleteCachedData: true)
                    scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
                },
                secondaryButton: .cancel(Text(L10n.t("common.cancel", "取消")))
            )
        case .deleteOfflineGroup(let group):
            let desc = group.isSeries ? L10n.f("downloads.text.035", "全部 %@ 集本地文件与记录", "\(group.downloadedEpisodeCount)") : L10n.t("downloads.text.034", "本地视频与离线记录")
            return Alert(
                title: Text(L10n.t("downloads.label.032", "删除离线文件")),
                message: Text(L10n.f("downloads.label.036", "确定删除「%1$@」的%2$@吗？此操作不可撤销。", "\(group.displayItem.name)", "\(desc)")),
                primaryButton: .destructive(Text(L10n.t("common.delete", "删除"))) {
                    if selectedSeriesGroupId == group.id { selectedSeriesGroupId = nil }
                    DonbyDownloadManager.shared.removeOfflineGroup(group)
                    scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
                },
                secondaryButton: .cancel(Text(L10n.t("common.cancel", "取消")))
            )
        case .deleteOfflineEpisode(let episode, let group):
            return Alert(
                title: Text(L10n.t("downloads.label.037", "删除离线单集")),
                message: Text(L10n.f("downloads.label.033", "确定删除「%@」的本地视频与离线记录吗？此操作不可撤销。", "\(episode.name)")),
                primaryButton: .destructive(Text(L10n.t("common.delete", "删除"))) {
                    DonbyDownloadManager.shared.removeOfflineEpisode(episode, in: group)
                    scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
                },
                secondaryButton: .cancel(Text(L10n.t("common.cancel", "取消")))
            )
        case .clearAllUnpinnedCache:
            return Alert(
                title: Text(L10n.t("downloads.label.028", "清理临时缓存")),
                message: Text(L10n.t("downloads.label.038", "确定清理所有未保存的在线播放分片缓存吗？已下载的离线影视不受影响。")),
                primaryButton: .destructive(Text(L10n.t("downloads.label.039", "清理"))) {
                    guard !isClearingCache else { return }
                    isClearingCache = true
                    Task {
                        await DonbyTurboCacheEngine.shared.clearAllUnpinnedCacheAsync()
                        isClearingCache = false
                        scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
                        appState.showToast(L10n.t("downloads.toast.040", "已清理临时缓存"), icon: "sparkles")
                    }
                },
                secondaryButton: .cancel(Text(L10n.t("common.cancel", "取消")))
            )
        }
    }

    private func downloadBudget(for serverId: UUID) -> Int {
        appState.servers.first(where: { $0.id == serverId }).map { appState.effectiveDownloadConnectionBudget(for: $0) } ?? 6
    }

    private func serverForGroup(_ group: OfflineLibraryGroup) -> EmbyServerConfig? {
        if let sid = group.serverId, let srv = appState.servers.first(where: { $0.id == sid }) { return srv }
        if let sIdStr = group.displayItem.serverId {
            return appState.servers.first(where: { $0.id.uuidString == sIdStr || $0.serverId == sIdStr })
        }
        return nil
    }

    private func isGroupWatched(_ group: OfflineLibraryGroup, watchedIds: Set<String>) -> Bool {
        if group.isSeries {
            let eps = group.episodesBySeason.values.flatMap { $0 }
            return !eps.isEmpty && eps.allSatisfy { watchedIds.contains($0.id) || $0.userData?.played == true || $0.progressFraction >= 0.90 }
        }
        let item = group.displayItem
        return watchedIds.contains(item.id) || item.userData?.played == true || item.progressFraction >= 0.90
    }

    private func groupProgress(_ group: OfflineLibraryGroup, progressById: [String: Double]) -> Double {
        guard !group.isSeries else { return 0 }
        return max(group.displayItem.progressFraction, progressById[group.displayItem.id] ?? 0)
    }

    private func playCachedSummary(_ summary: CachedMediaSummary) {
        if let snap = summary.itemSnapshot {
            let targetServer = appState.resolvedOwningServer(
                for: snap,
                preferredServerId: summary.serverId,
                cachedServerId: summary.serverId
            )
            Task { await appState.startPlayback(item: snap, preferOffline: false, serverOverride: targetServer) }
        } else if let url = URL(string: summary.sourceURLString) {
            appState.playDirectURL(url: url, title: summary.displayTitle)
        } else {
            appState.showToast(L10n.t("downloads.toast.041", "缓存条目缺少可用媒体链接"), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    private func revealURLInFinder(_ url: URL) { revealFilePathInFinder(url.path) }

    private func revealFilePathInFinder(_ path: String) {
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            appState.showToast(L10n.t("downloads.toast.042", "本地文件已被移动或删除"), icon: "exclamationmark.triangle.fill", isError: true)
            scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 0)
        }
    }

    private func syncStructuralState(from latestEntries: [DownloadEntry], statusIndex: DonbyDownloadStatusIndex?) {
        let nextKeys = latestEntries.map(DownloadEntryStructuralKey.init)
        if nextKeys != structuralKeys {
            structuralKeys = nextKeys
            entriesSnapshot = latestEntries
            entriesByItemId = Self.buildEntriesByItemId(latestEntries)
        }
        if libraryScanToken.entryCount != latestEntries.count { libraryScanToken.entryCount = latestEntries.count }
        if let statusIndex, libraryScanToken.statusRevision != statusIndex.revision { libraryScanToken.statusRevision = statusIndex.revision }
    }

    private func scheduleRefreshDiskUsage(runMigration: Bool, debounceNanoseconds: UInt64 = 180_000_000) {
        if !runMigration && isMigrating { needsPostMigrationScan = true; return }
        scanTask?.cancel()
        let scanId = UUID()
        activeScanId = scanId
        isRefreshing = true
        if runMigration {
            isMigrating = true
            needsPostMigrationScan = false
        }
        let serversSnapshot = appState.servers
        scanTask = Task {
            defer {
                if activeScanId == scanId {
                    isRefreshing = false
                    if runMigration { isMigrating = false }
                }
            }
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                guard !Task.isCancelled else { return }
            }
            if runMigration {
                await DonbyDownloadManager.shared.migrateLegacyCompletedDownloads(servers: serversSnapshot)
                guard !Task.isCancelled else { return }
            }
            await DonbyDownloadManager.shared.reconcilePlayableFilesAsync()
            guard !Task.isCancelled else { return }

            let entries = DonbyDownloadManager.shared.entries
            let excludedKeys = Set(entries.map(\.assetKey))
            async let usageTask = DonbyTurboCacheEngine.shared.calculateDiskUsageAsync()
            async let assetsTask = DonbyTurboCacheEngine.shared.listUnpinnedCachedAssetsAsync(excludingAssetKeys: excludedKeys)
            async let libraryTask = Task.detached(priority: .utility) { DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: entries) }.value

            let (usage, assets, scanned) = await (usageTask, assetsTask, libraryTask)
            guard !Task.isCancelled, activeScanId == scanId else { return }

            hasCompletedInitialScan = true
            missingAssetKeys = DonbyDownloadManager.shared.missingLocalFileAssetKeys
            if unpinnedCacheBytes != usage.unpinnedCacheBytes { unpinnedCacheBytes = usage.unpinnedCacheBytes }
            if cachedAssets != assets { cachedAssets = assets }
            if offlineLibraryGroups != scanned { offlineLibraryGroups = scanned }
            recomputeDisplayedGroups()

            if runMigration && needsPostMigrationScan {
                needsPostMigrationScan = false
                scheduleRefreshDiskUsage(runMigration: false, debounceNanoseconds: 100_000_000)
            }
        }
    }

    private func recomputeDisplayedGroups() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = offlineLibraryGroups.filter { group in
            if q.isEmpty { return true }
            if group.displayItem.name.lowercased().contains(q)
                || (group.displayItem.originalTitle?.lowercased().contains(q) ?? false)
                || group.serverName.lowercased().contains(q) { return true }
            return group.episodesBySeason.values.contains { eps in eps.contains { $0.name.lowercased().contains(q) } }
        }

        let sorted = filtered.sorted { a, b in
            let asc = sortAscending
            switch sortField {
            case .title:
                let cmp = a.displayItem.name.localizedStandardCompare(b.displayItem.name)
                return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case .kind:
                if a.isSeries != b.isSeries { return asc ? a.isSeries : !a.isSeries }
                return a.displayItem.name.localizedStandardCompare(b.displayItem.name) == .orderedAscending
            case .size:
                if a.totalSizeBytes != b.totalSizeBytes {
                    return asc ? (a.totalSizeBytes < b.totalSizeBytes) : (a.totalSizeBytes > b.totalSizeBytes)
                }
                return a.displayItem.name.localizedStandardCompare(b.displayItem.name) == .orderedAscending
            }
        }
        if displayedGroups != sorted { displayedGroups = sorted }
    }
}

private struct DownloadEntryStructuralKey: Equatable {
    let assetKey: String, title: String, subtitle: String?, serverName: String, resolutionBadge: String?
    let status: DownloadTaskStatus, origin: DownloadOrigin, isHiddenFromQueue: Bool
    let localVideoFilePath: String?, localFolderPath: String?, offlineSubtitlesCount: Int, errorMessage: String?

    init(_ entry: DownloadEntry) {
        assetKey = entry.assetKey; title = entry.title; subtitle = entry.subtitle; serverName = entry.serverName
        resolutionBadge = entry.resolutionBadge; status = entry.status; origin = entry.origin
        isHiddenFromQueue = entry.isHiddenFromQueue; localVideoFilePath = entry.localVideoFilePath
        localFolderPath = entry.localFolderPath; offlineSubtitlesCount = entry.offlineSubtitles.count; errorMessage = entry.errorMessage
    }
}

private struct DownloadLibraryScanToken: Equatable {
    var statusRevision: Int
    var entryCount: Int
}
