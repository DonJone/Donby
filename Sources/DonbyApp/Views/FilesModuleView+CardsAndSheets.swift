import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

struct FolderSummarySnapshot: Equatable, Sendable {
    let videoCount: Int
    let isAccessible: Bool
}

struct FolderScanResult: Sendable {
    let isAccessible: Bool
    let subfolders: [LocalMediaFolder]
    let videos: [LocalVideoFileInfo]
}

enum FilesFolderAccessHelper {
    static func withSecurityScope<T>(bookmarkData: Data?, fallbackPath: String, _ work: (String) -> T) -> T {
        var resolvedURL: URL?
        var didStartAccess = false
        if let bookmarkData {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                resolvedURL = url
                didStartAccess = url.startAccessingSecurityScopedResource()
            }
        }
        defer {
            if didStartAccess, let url = resolvedURL {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return work(resolvedURL?.path ?? fallbackPath)
    }

    static func summarizeFolder(_ folder: LocalMediaFolder) -> FolderSummarySnapshot {
        withSecurityScope(bookmarkData: folder.bookmarkData, fallbackPath: folder.path) { targetPath in
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: targetPath, isDirectory: &isDir), isDir.boolValue,
                  (try? fm.contentsOfDirectory(atPath: targetPath)) != nil else {
                return FolderSummarySnapshot(videoCount: 0, isAccessible: false)
            }
            return FolderSummarySnapshot(videoCount: AppState.countFolderVideos(path: targetPath), isAccessible: true)
        }
    }

    static func countVideos(bookmarkData: Data?, path: String) -> Int {
        withSecurityScope(bookmarkData: bookmarkData, fallbackPath: path) { resolvedRootPath in
            AppState.countFolderVideos(path: resolvedRootPath)
        }
    }

    static func scanFolder(rootBookmarkData: Data?, rootPath: String, targetPath: String) -> FolderScanResult {
        withSecurityScope(bookmarkData: rootBookmarkData, fallbackPath: rootPath) { resolvedRootPath in
            let effectiveTarget: String
            if targetPath == rootPath {
                effectiveTarget = resolvedRootPath
            } else if targetPath.hasPrefix(rootPath + "/") {
                effectiveTarget = resolvedRootPath + targetPath.dropFirst(rootPath.count)
            } else {
                effectiveTarget = targetPath
            }

            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: effectiveTarget, isDirectory: &isDir), isDir.boolValue else {
                return FolderScanResult(isAccessible: false, subfolders: [], videos: [])
            }
            let url = URL(fileURLWithPath: effectiveTarget)
            guard let items = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return FolderScanResult(isAccessible: false, subfolders: [], videos: [])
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
                if AppState.supportedVideoExtensions.contains(ext) {
                    videos.append(LocalVideoFileInfo(
                        name: entryURL.lastPathComponent,
                        path: entryURL.path,
                        fileSizeBytes: Int64(res?.fileSize ?? 0),
                        fileExtension: ext.uppercased(),
                        modifiedDate: res?.contentModificationDate ?? Date.distantPast
                    ))
                }
            }
            folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            videos.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return FolderScanResult(isAccessible: true, subfolders: folders, videos: videos)
        }
    }

    static func checkLocalPathsExistence(_ paths: [String]) -> [String: Bool] {
        let fm = FileManager.default
        var map: [String: Bool] = [:]
        map.reserveCapacity(paths.count)
        for path in paths where !path.isEmpty { map[path] = fm.fileExists(atPath: path) }
        return map
    }
}

extension FilesModuleView {
    // MARK: - Local Folder Card

    func localFolderCard(_ folder: LocalMediaFolder) -> some View {
        let isDefault = (folder.id.uuidString == appState.defaultFilesFolderId)
        let summary = folderSummaryById[folder.id]
        let isAccessible = summary?.isAccessible ?? true
        let countText: String = {
            guard let summary else { return L10n.t("files.cards.text.001", "扫描中…") }
            if !summary.isAccessible { return L10n.t("files.cards.text.002", "目录不可用") }
            return L10n.f("files.cards.text.003", "%@ 个视频", "\(summary.videoCount)")
        }()

        return HStack(spacing: 12) {
            Button {
                appState.browsingFolder = folder
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                !isAccessible
                                    ? Color(red: 0.92, green: 0.28, blue: 0.28).opacity(0.12)
                                    : (appState.isLightMode ? Color.black.opacity(0.045) : Color.white.opacity(0.07))
                            )
                            .frame(width: 42, height: 42)
                        if !isAccessible {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color(red: 0.92, green: 0.28, blue: 0.28))
                        } else {
                            FolderVectorIcon(
                                size: 19,
                                color: isDefault
                                    ? appState.accentColor
                                    : (appState.isLightMode ? Color(white: 0.30) : Color(white: 0.78))
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(folder.name)
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                .lineLimit(1)

                            if isDefault {
                                HStack(spacing: 3) {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 8.5))
                                    Text(L10n.t("files.cards.label.004", "默认"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .foregroundStyle(appState.accentTextColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule(style: .continuous).fill(appState.accentColor))
                            }
                        }

                        HStack(spacing: 5) {
                            Text(countText)
                                .font(.system(size: 11, weight: isAccessible ? .regular : .medium))
                                .monospacedDigit()
                                .foregroundStyle(
                                    isAccessible
                                        ? DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)
                                        : Color(red: 0.92, green: 0.28, blue: 0.28)
                                )
                            Text("·")
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            Text(shortenedPath(folder.path))
                                .font(.system(size: 11))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            LiquidGlassCircleMenu(systemImage: "ellipsis", size: 28, tooltip: L10n.t("files.cards.text.005", "文件夹操作")) {
                folderContextMenu(folder: folder, isDefault: isDefault, isAccessible: isAccessible)
            }
        }
        .padding(13)
        .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    !isAccessible
                        ? Color(red: 0.92, green: 0.28, blue: 0.28).opacity(0.45)
                        : (isDefault ? appState.accentColor.opacity(0.35) : DonbyGlassPalette.separator(isLight: appState.isLightMode)),
                    lineWidth: (isDefault || !isAccessible) ? 1.0 : 0.65
                )
        )
        .help(folder.path)
        .contextMenu {
            folderContextMenu(folder: folder, isDefault: isDefault, isAccessible: isAccessible)
        }
    }

    @ViewBuilder
    private func folderContextMenu(folder: LocalMediaFolder, isDefault: Bool, isAccessible: Bool) -> some View {
        Button {
            appState.browsingFolder = folder
        } label: {
            Label(L10n.t("files.cards.label.006", "打开文件夹"), systemImage: "folder")
        }
        Button {
            appState.setPresetDefaultFolder(id: folder.id)
        } label: {
            Label(isDefault ? L10n.t("files.cards.text.008", "取消默认打开") : L10n.t("files.cards.text.007", "设为默认打开"), systemImage: isDefault ? "star.slash" : "star.fill")
        }
        if !isAccessible {
            Button {
                openRelocateFolderDialog(for: folder)
            } label: {
                Label(L10n.t("files.cards.label.009", "重新指定位置..."), systemImage: "folder.badge.gearshape")
            }
        }
        if isAccessible {
            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
            } label: {
                Label(L10n.t("files.cards.label.010", "在访达中显示"), systemImage: "arrow.up.forward.app")
            }
        }
        Divider()
        Button(role: .destructive) {
            appState.removeLocalFolder(id: folder.id)
        } label: {
            Label(L10n.t("files.cards.label.011", "移出列表"), systemImage: "trash")
        }
    }

    // MARK: - Recent Local File & Direct URL Card

    func recentMediaCard(_ media: LocalOrURLMediaItem) -> some View {
        let resolvedURL = AppState.resolveMediaURL(from: media.urlString)
        let isMissing = media.isLocalFile && (localFileExistsByPath[resolvedURL.path] == false)
        let watchRec = watchRecord(for: media)
        let progress = watchRec?.progressRatio ?? 0
        let isWatched = progress >= 0.92
        let isInProgress = progress > 0 && progress < 0.92
        let badge = formatBadgeFor(media.urlString, isLocal: media.isLocalFile)

        return HStack(spacing: 12) {
            Button {
                playRecentMedia(media, fromBeginning: false)
            } label: {
                HStack(spacing: 12) {
                    recentMediaThumbnail(media: media, resolvedURL: resolvedURL, isMissing: isMissing, progress: progress, isWatched: isWatched, isInProgress: isInProgress)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(media.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                isMissing
                                    ? DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)
                                    : DonbyGlassPalette.primaryText(isLight: appState.isLightMode)
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 5) {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                            if isMissing {
                                Text(L10n.t("files.cards.label.012", "· 文件不存在"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(red: 0.92, green: 0.28, blue: 0.28))
                            } else if isInProgress {
                                Text(L10n.f("files.cards.label.013", "· 已看 %@%%", "\(Int(progress * 100))"))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(appState.accentColor)
                            } else {
                                Text("·")
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                Text(media.isLocalFile ? shortenedPath(media.urlString) : (resolvedURL.host ?? media.urlString))
                                    .font(.system(size: 11))
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        if !media.isLocalFile && isInProgress {
                            FractionalProgressBar(
                                fraction: progress,
                                color: appState.accentColor,
                                height: 2.5,
                                trackColor: appState.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
                            )
                            .padding(.top, 1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            LiquidGlassCircleMenu(systemImage: "ellipsis", size: 28, tooltip: L10n.t("files.cards.text.014", "更多操作")) {
                recentMediaContextMenu(media: media, resolvedURL: resolvedURL, isMissing: isMissing, progress: progress)
            }
        }
        .padding(12)
        .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isMissing
                        ? Color(red: 0.92, green: 0.28, blue: 0.28).opacity(0.35)
                        : DonbyGlassPalette.separator(isLight: appState.isLightMode),
                    lineWidth: 0.65
                )
        )
        .help(media.urlString)
        .contextMenu {
            recentMediaContextMenu(media: media, resolvedURL: resolvedURL, isMissing: isMissing, progress: progress)
        }
    }

    @ViewBuilder
    private func recentMediaThumbnail(
        media: LocalOrURLMediaItem,
        resolvedURL: URL,
        isMissing: Bool,
        progress: Double,
        isWatched: Bool,
        isInProgress: Bool
    ) -> some View {
        if media.isLocalFile {
            let stem = resolvedURL.deletingPathExtension().lastPathComponent
            let sidecar = resolvedURL.deletingLastPathComponent().appendingPathComponent("\(stem)-thumb.jpg")
            ZStack {
                LocalFileThumbView(
                    mediaURL: resolvedURL,
                    sidecarURL: sidecar,
                    cacheToken: "recent|\(resolvedURL.path)",
                    isVideo: !isMissing,
                    width: 64,
                    height: 38,
                    cornerRadius: 6
                ) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(appState.isLightMode ? Color.black.opacity(0.055) : Color.white.opacity(0.08))
                            .frame(width: 64, height: 38)
                        Image(systemName: isMissing ? "exclamationmark.triangle" : "film")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(
                                isMissing
                                    ? Color(red: 0.92, green: 0.28, blue: 0.28)
                                    : (appState.isLightMode ? Color(white: 0.35) : Color(white: 0.78))
                            )
                    }
                }

                if isWatched && !isMissing {
                    VStack {
                        HStack {
                            Spacer()
                            DonbyWatchedBadgeView(size: 16)
                                .padding(3)
                        }
                        Spacer()
                    }
                } else if isInProgress && !isMissing {
                    VStack {
                        Spacer()
                        FractionalProgressBar(
                            fraction: progress,
                            color: appState.overlayAccentColor,
                            height: 2.5,
                            trackColor: Color.white.opacity(0.24)
                        )
                        .padding(.horizontal, 4)
                        .padding(.bottom, 3)
                    }
                }
            }
            .frame(width: 64, height: 38)
        } else {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                        .frame(width: 38, height: 38)
                    Image(systemName: "link")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(appState.isLightMode ? Color(white: 0.32) : Color(white: 0.80))
                }
                if isWatched {
                    DonbyWatchedBadgeView(size: 15)
                        .offset(x: 3, y: -3)
                }
            }
            .frame(width: 38, height: 38)
        }
    }

    @ViewBuilder
    private func recentMediaContextMenu(
        media: LocalOrURLMediaItem,
        resolvedURL: URL,
        isMissing: Bool,
        progress: Double
    ) -> some View {
        let isInProgress = progress > 0 && progress < 0.92
        if !isMissing {
            Button {
                playRecentMedia(media, fromBeginning: false)
            } label: {
                Label(isInProgress ? L10n.f("files.cards.text.015", "继续播放 (%@%%)", "\(Int(progress * 100))") : L10n.t("common.play", "播放"), systemImage: "play.fill")
            }
            if progress > 0 {
                Button {
                    playRecentMedia(media, fromBeginning: true)
                } label: {
                    Label(L10n.t("files.cards.label.016", "从头播放"), systemImage: "backward.end.fill")
                }
            }
        }
        if media.isLocalFile && !isMissing {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([resolvedURL])
            } label: {
                Label(L10n.t("files.cards.label.010", "在访达中显示"), systemImage: "folder")
            }
        }
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(media.urlString, forType: .string)
            appState.showToast(media.isLocalFile ? L10n.t("files.cards.text.018", "已复制文件路径") : L10n.t("files.cards.text.017", "已复制直链"), icon: "doc.on.doc.fill")
        } label: {
            Label(media.isLocalFile ? L10n.t("files.cards.text.020", "复制路径") : L10n.t("files.cards.text.019", "复制链接"), systemImage: "doc.on.doc")
        }
        Divider()
        Button(role: .destructive) {
            appState.deleteRecentMedia(id: media.id)
        } label: {
            Label(L10n.t("files.cards.label.011", "移出列表"), systemImage: "trash")
        }
    }

    // MARK: - Drag Overlay & Empty States

    var dropOverlay: some View {
        ZStack {
            Color.black.opacity(appState.isLightMode ? 0.28 : 0.56)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(appState.accentColor)
                Text(L10n.t("files.cards.label.021", "松开以播放本地媒体"))
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(L10n.t("files.cards.label.022", "支持视频文件与文件夹"))
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 26)
            .donbyLiquidGlassRect(cornerRadius: 18, tint: nil, interactive: false, isHovered: true)
        }
        .allowsHitTesting(false)
    }

    var searchEmptyState: some View {
        VStack(spacing: 12) {
            Text(L10n.f("files.cards.label.023", "未找到匹配“%@”的内容", "\(searchQuery)"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Button {
                searchQuery = ""
            } label: {
                Text(L10n.t("files.cards.label.024", "清空搜索"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(appState.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    var overviewEmptyState: some View {
        let title: String
        switch scope {
        case .all: title = L10n.t("files.empty.all", "暂无本地媒体或直链")
        case .folders: title = L10n.t("files.empty.folders", "暂无本地文件夹")
        case .recentFiles: title = L10n.t("files.empty.recentFiles", "暂无最近打开的本地文件")
        case .directURLs: title = L10n.t("files.empty.directURLs", "暂无网络直链")
        }

        return VStack(spacing: 14) {
            Text(title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            HStack(spacing: 10) {
                if scope == .all || scope == .folders {
                    Button {
                        openAddFolderDialog()
                    } label: {
                        Text(L10n.t("files.cards.label.025", "添加文件夹"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(appState.accentTextColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule(style: .continuous).fill(appState.accentColor))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if scope == .all || scope == .recentFiles {
                    Button {
                        openLocalFileDialog()
                    } label: {
                        Text(L10n.t("files.cards.label.026", "打开文件"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .donbyLiquidGlassCapsule()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if scope == .all || scope == .directURLs {
                    Button {
                        directURLInput = ""
                        directNameInput = ""
                        directURLValidationError = nil
                        showDirectURLSheet = true
                    } label: {
                        Text(L10n.t("files.cards.label.027", "网络直链"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .donbyLiquidGlassCapsule()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    // MARK: - Direct URL Sheet

    var directURLSheetContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("files.cards.label.028", "网络直链播放"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("files.cards.label.029", "名称（选填）"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                TextField(L10n.t("files.cards.placeholder.030", "自定义标题"), text: $directNameInput)
                    .font(.system(size: 13))
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("files.cards.label.031", "流媒体 URL"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                TextField("https://example.com/stream.m3u8", text: $directURLInput)
                    .font(.system(size: 13))
                    .donbyFlatTextField(isLight: appState.isLightMode)
                    .onSubmit { submitDirectURL() }
                    .donbyOnChange(of: directURLInput) { _ in
                        if directURLValidationError != nil {
                            directURLValidationError = nil
                        }
                    }

                if let error = directURLValidationError {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(red: 0.92, green: 0.28, blue: 0.28))
                } else {
                    Text(L10n.t("files.cards.label.032", "支持 http / https / rtsp / rtmp / mms / srt 协议"))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }

            HStack(spacing: 10) {
                Spacer()
                Button {
                    showDirectURLSheet = false
                } label: {
                    Text(L10n.t("common.cancel", "取消"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7.5)
                        .donbyLiquidGlassCapsule()
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                LiquidGlassCapsuleButton(
                    title: L10n.t("files.cards.title.033", "立即播放"),
                    systemImage: "play.fill",
                    tint: appState.accentColor,
                    textColorOverride: appState.accentTextColor,
                    horizontalPadding: 18,
                    verticalPadding: 7.5,
                    fontSize: 12.5
                ) {
                    submitDirectURL()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 460)
        .background(DonbyGlassPalette.canvas(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.8)
        )
    }

    private func submitDirectURL() {
        let trimmedInput = directURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else {
            directURLValidationError = L10n.t("files.cards.text.034", "请输入流媒体 URL")
            return
        }
        guard let url = URL(string: trimmedInput),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "rtsp", "rtmp", "rtmps", "mms", "mmsh", "srt"].contains(scheme),
              let host = url.host,
              !host.isEmpty else {
            directURLValidationError = L10n.t("files.cards.text.035", "请输入有效的 http / https / rtsp / rtmp / mms / srt 地址")
            return
        }

        let trimmedTitle = directNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let derivedName = url.deletingPathExtension().lastPathComponent
        let title = !trimmedTitle.isEmpty
            ? trimmedTitle
            : ((!derivedName.isEmpty && derivedName != "/") ? derivedName : host)

        directURLValidationError = nil
        showDirectURLSheet = false
        appState.playDirectURL(url: url, title: title)
    }

    func formatByteCount(_ bytes: Int64) -> String {
        if bytes >= 1024 * 1024 * 1024 {
            return String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        }
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    func formatModifiedDate(_ date: Date) -> String { Self.folderDateFormatter.string(from: date) }

    func shortenedPath(_ path: String) -> String { path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

    private static let folderDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var collected: [URL] = []
    private let completion: ([URL]) -> Void

    init(expectedCount: Int, completion: @escaping ([URL]) -> Void) {
        self.remaining = expectedCount
        self.completion = completion
    }

    func append(_ url: URL?) {
        lock.lock()
        if let url { collected.append(url) }
        remaining -= 1
        let isDone = (remaining <= 0)
        let snapshot = isDone ? collected : []
        lock.unlock()
        if isDone { completion(snapshot) }
    }
}
