import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DonbyCore
import DonbyNetwork

// MARK: - Files Browser Models & View State

enum FilesOverviewScope: String, CaseIterable, Hashable {
    case all = "全部"
    case folders = "本地文件夹"
    case recentFiles = "最近文件"
    case directURLs = "网络直链"
    var localizedTitle: String { L10n.t("files.scope.\(self)", rawValue) }
}

enum FilesSortField: String, CaseIterable, Hashable {
    case name = "名称"
    case modifiedDate = "修改日期"
    case fileSize = "文件大小"
    var localizedTitle: String { L10n.t("files.sort.\(self)", rawValue) }
}

enum FilesBrowserLayout: String, CaseIterable, Hashable {
    case grid = "网格"
    case list = "列表"
    var localizedTitle: String { L10n.t("files.layout.\(self)", rawValue) }
}

struct FolderCountTaskKey: Equatable {
    let folderIds: [UUID]
    let paths: [String]
    let nonce: Int
}

struct FolderScanTaskKey: Equatable {
    let path: String
    let nonce: Int
}

struct LocalExistenceTaskKey: Equatable {
    let paths: [String]
    let nonce: Int
}

// MARK: - Files Module View

public struct FilesModuleView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("donby.filesBrowserLayout.v1") var browserLayoutRaw: String = FilesBrowserLayout.grid.rawValue

    @State var scope: FilesOverviewScope = .all
    @State var searchQuery: String = ""
    @State var folderSearchQuery: String = ""
    @State var sortField: FilesSortField = .name
    @State var sortAscending: Bool = true
    @State var isDropTargeted: Bool = false

    @State var showDirectURLSheet: Bool = false
    @State var directURLInput: String = ""
    @State var directNameInput: String = ""
    @State var directURLValidationError: String? = nil

    @State var folderScanByPath: [String: FolderScanResult] = [:]
    @State var folderSummaryById: [UUID: FolderSummarySnapshot] = [:]
    @State var folderNavStack: [LocalMediaFolder] = []
    @State var completedDownloadByVideoPath: [String: DownloadEntry] = [:]
    @State var localFileExistsByPath: [String: Bool] = [:]
    @State var watchRecordByKey: [String: WatchRecordItem] = [:]
    @State var refreshNonce: Int = 0
    @State var isRefreshing: Bool = false

    @State private var completedAssetKeys: [String] = DonbyDownloadManager.shared.entries.compactMap {
        $0.status == .completed ? $0.assetKey : nil
    }

    private let supportedTypes: [UTType] = {
        var types: [UTType] = [.movie, .video, .quickTimeMovie, .mpeg4Movie]
        let extensions = ["mkv", "avi", "webm", "ts", "flv", "m4v", "strm", "iso"]
        types.append(contentsOf: extensions.compactMap { UTType(filenameExtension: $0) })
        return types
    }()

    public init() {}

    var activeBrowseFolder: LocalMediaFolder? {
        folderNavStack.last ?? appState.browsingFolder
    }

    var browserLayout: FilesBrowserLayout {
        FilesBrowserLayout(rawValue: browserLayoutRaw) ?? .grid
    }

    private var normalizedSearch: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var visibleLocalFolders: [LocalMediaFolder] {
        let offlineRootPath = DonbyOfflineLibraryStorage.moviesDonbyRootURL.standardizedFileURL.path
        return appState.localFolders.filter { folder in
            let standardized = URL(fileURLWithPath: folder.path).standardizedFileURL.path
            if standardized == offlineRootPath { return false }
            if folder.name == "Donby 离线影视库" && standardized.hasSuffix("/Movies/Donby") { return false }
            return true
        }
    }

    var filteredFolders: [LocalMediaFolder] {
        guard scope == .all || scope == .folders else { return [] }
        let q = normalizedSearch
        if q.isEmpty { return visibleLocalFolders }
        return visibleLocalFolders.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }
    }

    var filteredRecentFiles: [LocalOrURLMediaItem] {
        guard scope == .all || scope == .recentFiles else { return [] }
        return filteredMediaItems(isLocal: true)
    }

    var filteredDirectURLs: [LocalOrURLMediaItem] {
        guard scope == .all || scope == .directURLs else { return [] }
        return filteredMediaItems(isLocal: false)
    }

    private func filteredMediaItems(isLocal: Bool) -> [LocalOrURLMediaItem] {
        let q = normalizedSearch
        return appState.urlMediaItems.filter { item in
            guard item.isLocalFile == isLocal else { return false }
            return q.isEmpty || item.name.lowercased().contains(q) || item.urlString.lowercased().contains(q)
        }
    }

    var missingRecentFilesCount: Int {
        filteredRecentFiles.filter { item in
            let path = AppState.resolveMediaURL(from: item.urlString).path
            return localFileExistsByPath[path] == false
        }.count
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 0) {
                if let folder = activeBrowseFolder {
                    folderDetailHeader(folder)
                } else {
                    filesMainTopBar
                }

                Divider().opacity(appState.isLightMode ? 0.35 : 0.12)

                if let folder = activeBrowseFolder {
                    folderDetailContent(folder)
                } else {
                    filesOverviewContent
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DonbyGlassPalette.canvas(for: appState.surfaceStyle))
            .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers)
                return true
            }

            if isDropTargeted {
                dropOverlay
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $showDirectURLSheet) {
            directURLSheetContent
                .environment(\.donbySurfaceStyle, appState.surfaceStyle)
                .preferredColorScheme(appState.colorScheme)
        }
        .onAppear {
            rebuildWatchRecordIndex(from: appState.watchHistoryStore.watchHistory)
            refreshNonce &+= 1
        }
        .donbyOnChange(of: appState.browsingFolder?.id) { _ in
            folderNavStack = []
            folderSearchQuery = ""
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshNonce &+= 1
        }
        .onReceive(appState.watchHistoryStore.$watchHistory) { records in
            rebuildWatchRecordIndex(from: records)
        }
        .onReceive(
            DonbyDownloadManager.shared.$entries
                .map { entries in
                    entries.compactMap { $0.status == .completed ? $0.assetKey : nil }
                }
                .removeDuplicates()
        ) { keys in
            completedAssetKeys = keys
        }
        .task(id: completedAssetKeys) {
            let entries = DonbyDownloadManager.shared.entries
            let byPath = await Task.detached(priority: .utility) { () -> [String: DownloadEntry] in
                let fm = FileManager.default
                var map: [String: DownloadEntry] = [:]
                map.reserveCapacity(entries.count)
                for entry in entries where entry.status == .completed {
                    guard let path = entry.localVideoFilePath, !path.isEmpty,
                          map[path] == nil,
                          fm.fileExists(atPath: path) else { continue }
                    map[path] = entry
                }
                return map
            }.value
            guard !Task.isCancelled else { return }
            completedDownloadByVideoPath = byPath
        }
        .task(id: FolderCountTaskKey(
            folderIds: visibleLocalFolders.map(\.id),
            paths: visibleLocalFolders.map(\.path),
            nonce: refreshNonce
        )) {
            let folders = visibleLocalFolders
            isRefreshing = true
            defer { isRefreshing = false }
            let summaries = await Task.detached(priority: .utility) {
                await withTaskGroup(of: (UUID, FolderSummarySnapshot).self) { group in
                    for folder in folders {
                        group.addTask {
                            (folder.id, FilesFolderAccessHelper.summarizeFolder(folder))
                        }
                    }
                    var map: [UUID: FolderSummarySnapshot] = [:]
                    for await (id, snapshot) in group {
                        map[id] = snapshot
                    }
                    return map
                }
            }.value
            guard !Task.isCancelled else { return }
            folderSummaryById = summaries
        }
        .task(id: FolderScanTaskKey(path: activeBrowseFolder?.path ?? "", nonce: refreshNonce)) {
            guard let folder = activeBrowseFolder else { return }
            let rootBookmark = appState.browsingFolder?.bookmarkData ?? folder.bookmarkData
            let rootPath = appState.browsingFolder?.path ?? folder.path
            let folderId = folder.id
            let folderPath = folder.path
            let isRootLevel = folderNavStack.isEmpty
            isRefreshing = true
            defer { isRefreshing = false }

            let result = await Task.detached(priority: .userInitiated) {
                let scan = FilesFolderAccessHelper.scanFolder(
                    rootBookmarkData: rootBookmark,
                    rootPath: rootPath,
                    targetPath: folderPath
                )
                let count = isRootLevel && scan.isAccessible
                    ? FilesFolderAccessHelper.countVideos(bookmarkData: rootBookmark, path: rootPath)
                    : nil
                return (scan, count)
            }.value
            guard !Task.isCancelled else { return }
            folderScanByPath[folderPath] = result.0
            if isRootLevel, let count = result.1 {
                folderSummaryById[folderId] = FolderSummarySnapshot(videoCount: count, isAccessible: result.0.isAccessible)
            }
        }
        .task(id: LocalExistenceTaskKey(
            paths: appState.urlMediaItems.filter(\.isLocalFile).map(\.urlString),
            nonce: refreshNonce
        )) {
            let paths = appState.urlMediaItems
                .filter(\.isLocalFile)
                .map { AppState.resolveMediaURL(from: $0.urlString).path }
            let map = await Task.detached(priority: .utility) {
                FilesFolderAccessHelper.checkLocalPathsExistence(paths)
            }.value
            guard !Task.isCancelled else { return }
            localFileExistsByPath = map
        }
    }

    // MARK: - Top Bar

    private var filesMainTopBar: some View {
        HStack(alignment: .center, spacing: 8) {
            if appState.isSidebarCollapsed {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        appState.isSidebarCollapsed = false
                    }
                } label: {
                    DonbyToolbarCircleView(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .focusable(false)
                .padding(.leading, appState.collapsedSidebarLeadingPadding)
            }

            Text(L10n.t("files.label.001", "文件"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .fixedSize()

            DonbySegmentedControl(
                options: FilesOverviewScope.allCases,
                selection: $scope,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                fontSize: 11.5,
                horizontalPadding: 7.5,
                verticalPadding: 5,
                title: { $0.localizedTitle }
            )
            .fixedSize()

            Spacer(minLength: 4)

            DonbySearchPillField(placeholder: L10n.t("common.search", "搜索"), text: $searchQuery, width: 155)

            FilesAddMenuButton(
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                onAddFolder: { openAddFolderDialog() },
                onOpenFile: { openLocalFileDialog() },
                onOpenDirectURL: {
                    directURLInput = ""
                    directNameInput = ""
                    directURLValidationError = nil
                    showDirectURLSheet = true
                }
            )

            ToolbarVectorButton(tooltip: L10n.t("files.text.002", "刷新目录与文件状态")) {
                refreshNonce &+= 1
            } icon: { hovered in
                RefreshVectorIcon(
                    size: 14,
                    color: hovered ? appState.accentColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode),
                    isSpinning: isRefreshing
                )
            }
        }
        .padding(.horizontal, 24)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .frame(height: 54)
    }

    // MARK: - Overview Content

    private var filesOverviewContent: some View {
        let hasVisibleContent = !filteredFolders.isEmpty || !filteredRecentFiles.isEmpty || !filteredDirectURLs.isEmpty

        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !hasVisibleContent {
                    if !normalizedSearch.isEmpty {
                        searchEmptyState
                    } else {
                        overviewEmptyState
                    }
                } else {
                    if !filteredFolders.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            sectionHeader(title: L10n.t("files.title.003", "本地文件夹"), count: filteredFolders.count) {
                                Button {
                                    openAddFolderDialog()
                                } label: {
                                    Text(L10n.t("common.add", "添加"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(appState.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 14)], spacing: 14) {
                                ForEach(filteredFolders) { folder in
                                    localFolderCard(folder)
                                }
                            }
                        }
                    }

                    if !filteredRecentFiles.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            sectionHeader(title: L10n.t("files.title.004", "最近文件"), count: filteredRecentFiles.count) {
                                if missingRecentFilesCount > 0 {
                                    Button {
                                        clearMissingRecentFiles()
                                    } label: {
                                        Text(L10n.f("files.label.005", "清理失效记录 (%@)", "\(missingRecentFilesCount)"))
                                            .font(.system(size: 11.5, weight: .medium))
                                            .monospacedDigit()
                                            .foregroundStyle(Color(red: 0.92, green: 0.28, blue: 0.28))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color(red: 0.92, green: 0.28, blue: 0.28).opacity(0.10))
                                            .clipShape(Capsule())
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 14)], spacing: 14) {
                                ForEach(filteredRecentFiles) { media in
                                    recentMediaCard(media)
                                }
                            }
                        }
                    }

                    if !filteredDirectURLs.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            sectionHeader(title: L10n.t("files.title.006", "网络直链"), count: filteredDirectURLs.count) {
                                Button {
                                    directURLInput = ""
                                    directNameInput = ""
                                    directURLValidationError = nil
                                    showDirectURLSheet = true
                                } label: {
                                    Text(L10n.t("common.add", "添加"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(appState.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 14)], spacing: 14) {
                                ForEach(filteredDirectURLs) { media in
                                    recentMediaCard(media)
                                }
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func sectionHeader<Accessory: View>(
        title: String,
        count: Int,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Text("\(count)")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            Spacer()
            accessory()
        }
    }

    // MARK: - Watch Progress Lookup & Playback Helpers

    func rebuildWatchRecordIndex(from records: [WatchRecordItem]) {
        var map: [String: WatchRecordItem] = [:]
        map.reserveCapacity(records.count * 2)
        for rec in records {
            if map[rec.id] == nil {
                map[rec.id] = rec
            }
            if let stream = rec.streamURLString, !stream.isEmpty {
                let norm = stream.hasPrefix("file://") ? (URL(string: stream)?.path ?? stream) : stream
                if map[norm] == nil {
                    map[norm] = rec
                }
            }
        }
        watchRecordByKey = map
    }

    func watchRecord(forLocalPath path: String) -> WatchRecordItem? {
        if let direct = watchRecordByKey["local:\(path)"] ?? watchRecordByKey[path] {
            return direct
        }
        if let offline = completedDownloadByVideoPath[path],
           let byEmby = watchRecordByKey["emby:\(offline.itemId)"] {
            return byEmby
        }
        return nil
    }

    func watchRecord(for media: LocalOrURLMediaItem) -> WatchRecordItem? {
        if media.isLocalFile {
            let path = AppState.resolveMediaURL(from: media.urlString).path
            return watchRecord(forLocalPath: path)
        }
        return watchRecordByKey["url:\(media.urlString)"] ?? watchRecordByKey[media.urlString]
    }

    func playLocalVideo(url: URL, title: String, fromBeginning: Bool = false) {
        if let offlineEntry = completedDownloadByVideoPath[url.path] {
            appState.playOfflineDownload(offlineEntry, fromBeginning: fromBeginning)
            return
        }
        let startSeconds: Double
        if fromBeginning {
            startSeconds = 0
        } else if let rec = watchRecord(forLocalPath: url.path),
                  rec.progressRatio > 0 && rec.progressRatio < 0.92 {
            startSeconds = rec.positionSeconds
        } else {
            startSeconds = 0
        }
        appState.playDirectURL(url: url, title: title, startSeconds: startSeconds)
    }

    func playRecentMedia(_ media: LocalOrURLMediaItem, fromBeginning: Bool = false) {
        let url = AppState.resolveMediaURL(from: media.urlString)
        if media.isLocalFile {
            if localFileExistsByPath[url.path] == false {
                appState.showToast(L10n.t("files.toast.007", "本地文件已移动或删除"), icon: "exclamationmark.triangle", isError: true)
                return
            }
            playLocalVideo(url: url, title: media.name, fromBeginning: fromBeginning)
            return
        }
        let startSeconds: Double
        if fromBeginning {
            startSeconds = 0
        } else if let rec = watchRecord(for: media),
                  rec.progressRatio > 0 && rec.progressRatio < 0.92 {
            startSeconds = rec.positionSeconds
        } else {
            startSeconds = 0
        }
        appState.playDirectURL(url: url, title: media.name, startSeconds: startSeconds)
    }

    func clearMissingRecentFiles() {
        let missingIds = appState.urlMediaItems.compactMap { item -> UUID? in
            guard item.isLocalFile else { return nil }
            let path = AppState.resolveMediaURL(from: item.urlString).path
            return localFileExistsByPath[path] == false ? item.id : nil
        }
        guard !missingIds.isEmpty else { return }
        for id in missingIds {
            appState.deleteRecentMedia(id: id)
        }
        appState.showToast(L10n.f("files.toast.008", "已清理 %@ 条失效记录", "\(missingIds.count)"), icon: "trash")
    }

    // MARK: - File Panels & Drag-Drop

    func openLocalFileDialog() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("files.text.009", "选择本地视频文件")
        panel.allowedContentTypes = supportedTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            let title = url.deletingPathExtension().lastPathComponent
            playLocalVideo(url: url, title: title, fromBeginning: false)
        }
    }

    func openAddFolderDialog() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("files.text.010", "添加媒体文件夹")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("common.add", "添加")
        if panel.runModal() == .OK {
            for url in panel.urls {
                appState.addLocalFolder(url: url)
            }
        }
    }

    func openRelocateFolderDialog(for folder: LocalMediaFolder) {
        let panel = NSOpenPanel()
        panel.title = L10n.t("files.text.011", "重新指定文件夹位置")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("files.text.012", "选择")
        if panel.runModal() == .OK, let url = panel.url {
            appState.relocateLocalFolder(id: folder.id, newURL: url)
            refreshNonce &+= 1
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        let collector = DroppedURLCollector(expectedCount: providers.count) { urls in
            Task { @MainActor in
                self.processDroppedURLs(urls)
            }
        }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let resolved = Self.extractURL(from: item)
                    collector.append(resolved)
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    let resolved = Self.extractURL(from: item)
                    collector.append(resolved)
                }
            } else {
                collector.append(nil)
            }
        }
    }

    private nonisolated static func extractURL(from item: NSSecureCoding?) -> URL? {
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
        }
        if let url = item as? URL {
            return url
        }
        if let str = item as? String {
            return URL(string: str)
        }
        return nil
    }

    private func processDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var folders: [URL] = []
        var videos: [URL] = []
        var unsupportedCount = 0

        for url in urls {
            if url.isFileURL || url.scheme == "file" {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    folders.append(url)
                } else if AppState.supportedVideoExtensions.contains(url.pathExtension.lowercased()) {
                    videos.append(url)
                } else {
                    unsupportedCount += 1
                }
            } else if let scheme = url.scheme?.lowercased(),
                      ["http", "https", "rtsp", "rtmp", "rtmps", "mms", "mmsh", "srt"].contains(scheme),
                      url.host?.isEmpty == false {
                videos.append(url)
            } else {
                unsupportedCount += 1
            }
        }

        for dir in folders {
            appState.addLocalFolder(url: dir)
        }

        let sortedVideos = videos.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        for (idx, videoURL) in sortedVideos.enumerated() {
            let rawTitle = videoURL.deletingPathExtension().lastPathComponent
            let title = rawTitle.isEmpty ? L10n.t("files.text.013", "本地视频") : rawTitle
            if idx == 0 {
                if videoURL.isFileURL || videoURL.scheme == "file" {
                    playLocalVideo(url: videoURL, title: title, fromBeginning: false)
                } else {
                    appState.playDirectURL(url: videoURL, title: title)
                }
            } else {
                let isLocal = videoURL.isFileURL || videoURL.scheme == "file"
                let urlStr = isLocal ? videoURL.path : videoURL.absoluteString
                appState.addRecentMedia(name: title, urlString: urlStr, isLocal: isLocal)
            }
        }

        if folders.isEmpty && sortedVideos.isEmpty && unsupportedCount > 0 {
            appState.showToast(L10n.t("files.toast.014", "不支持的文件格式"), icon: "exclamationmark.triangle", isError: true)
        }
    }

    func formatBadgeFor(_ urlStr: String, isLocal: Bool) -> String {
        if isLocal {
            let ext = (urlStr as NSString).pathExtension.uppercased()
            return ext.isEmpty ? "FILE" : ext
        }
        let lower = urlStr.lowercased()
        if lower.contains(".m3u8") { return "HLS" }
        if lower.contains(".mpd") { return "DASH" }
        if let scheme = URL(string: urlStr)?.scheme?.uppercased(),
           ["RTSP", "RTMP", "RTMPS", "MMS", "SRT"].contains(scheme) {
            return scheme
        }
        let ext = (URL(string: urlStr)?.pathExtension ?? "").uppercased()
        return ext.isEmpty ? "STREAM" : ext
    }
}

private struct FilesAddMenuButton: View {
    let accentColor: Color
    let accentTextColor: Color
    let onAddFolder: () -> Void
    let onOpenFile: () -> Void
    let onOpenDirectURL: () -> Void

    @State private var hoverBox = DonbyMenuHoverBox()
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            PlusVectorIcon(size: 10.5, color: accentTextColor)
            Text(L10n.t("common.add", "添加"))
                .font(.system(size: 12, weight: .semibold))
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .opacity(0.85)
        }
        .foregroundStyle(accentTextColor)
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(accentColor.opacity(isHovered ? 0.90 : 1.0))
        )
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .allowsHitTesting(false)
        .onAppear {
            hoverBox.onHoverChange = { isHovered = $0 }
            isHovered = hoverBox.isHovered
        }
        .onDisappear {
            hoverBox.setHovered(false)
            isHovered = false
        }
        .overlay {
            Menu {
                Button(action: onAddFolder) {
                    Label(L10n.t("files.label.015", "添加本地文件夹..."), systemImage: "folder.badge.plus")
                }
                Button(action: onOpenFile) {
                    Label(L10n.t("files.label.016", "打开本地视频文件..."), systemImage: "film")
                }
                Button(action: onOpenDirectURL) {
                    Label(L10n.t("files.label.017", "打开网络直链..."), systemImage: "link")
                }
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
            .onHover { hoverBox.setHovered($0) }
            .onDisappear { hoverBox.setHovered(false) }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                hoverBox.setHovered(false)
            }
        }
        .fixedSize()
        .help(L10n.t("files.help.018", "添加本地文件夹、打开视频或网络直链"))
    }
}
