import SwiftUI
import AppKit
import AVFoundation
import ImageIO
import DonbyCore
import DonbyNetwork
import DonbyKernelC

// MARK: - Bounded Async Thumbnail Loader

private actor LocalThumbConcurrencyGate {
    static let shared = LocalThumbConcurrencyGate()
    private let maxConcurrent = 4
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if activeCount < maxConcurrent { activeCount += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if !waiters.isEmpty { waiters.removeFirst().resume() }
        else { activeCount = max(0, activeCount - 1) }
    }
}

struct LocalFileThumbView<Placeholder: View>: View {
    let mediaURL: URL
    let sidecarURL: URL
    let cacheToken: String
    let isVideo: Bool
    let width: CGFloat?
    let height: CGFloat
    let cornerRadius: CGFloat
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var image: NSImage? = nil
    @State private var loadedToken: String = ""

    private var playerFrameKey: String? { isVideo ? "local_frame_\(mediaURL.path)" : nil }
    private var thumbKey: String { "local_thumb_\(cacheToken)" }

    private var cachedMemoryImage: NSImage? {
        if let playerFrameKey, let img = ArtworkImageCache.shared.imageFromMemory(for: playerFrameKey) {
            return img
        }
        return ArtworkImageCache.shared.imageFromMemory(for: thumbKey)
    }

    var body: some View {
        let resolvedImage: NSImage? = (loadedToken == cacheToken ? image : nil) ?? cachedMemoryImage

        Group {
            if let img = resolvedImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .frame(maxWidth: width == nil ? .infinity : nil)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                placeholder()
            }
        }
        .task(id: cacheToken) {
            image = nil
            loadedToken = ""
            if let mem = cachedMemoryImage {
                image = mem
                loadedToken = cacheToken
                return
            }
            let maxPixelSize = max(width ?? 240, height) * 2.0
            await LocalThumbConcurrencyGate.shared.acquire()
            if Task.isCancelled {
                await LocalThumbConcurrencyGate.shared.release()
                return
            }
            let loaded = await Self.loadThumbnail(
                sidecarURL: sidecarURL,
                mediaURL: mediaURL,
                isVideo: isVideo,
                maxPixelSize: maxPixelSize,
                cacheKey: thumbKey
            )
            await LocalThumbConcurrencyGate.shared.release()
            if !Task.isCancelled, let loaded {
                image = loaded
                loadedToken = cacheToken
            }
        }
    }

    @MainActor
    private static func loadThumbnail(
        sidecarURL: URL,
        mediaURL: URL,
        isVideo: Bool,
        maxPixelSize: CGFloat,
        cacheKey: String
    ) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let isStrm = mediaURL.pathExtension.lowercased() == "strm"
        let sidecarCandidates: [URL] = if isStrm {
            [
                sidecarURL,
                mediaURL.deletingLastPathComponent().appendingPathComponent("poster.jpg"),
                mediaURL.deletingLastPathComponent().appendingPathComponent("folder.jpg")
            ]
        } else {
            [sidecarURL]
        }

        let sidecarCG: CGImage? = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            for candidate in sidecarCandidates {
                guard fm.fileExists(atPath: candidate.path),
                      let src = CGImageSourceCreateWithURL(candidate as CFURL, nil),
                      let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                    continue
                }
                return cgImg
            }
            return nil
        }.value

        if let sidecarCG {
            let img = NSImage(cgImage: sidecarCG, size: NSSize(width: sidecarCG.width, height: sidecarCG.height))
            ArtworkImageCache.shared.store(img, for: cacheKey)
            return img
        }

        guard isVideo, !Task.isCancelled else { return nil }

        let effectiveMediaURL: URL
        if isStrm {
            let resolvedLocalURL: URL? = await Task.detached(priority: .utility) {
                guard let resolved = try? StrmFileParser.resolve(fileURL: mediaURL),
                      !resolved.isRemote else {
                    return nil
                }
                return resolved.targetURL
            }.value
            guard let resolvedLocalURL, !Task.isCancelled else {
                return nil
            }
            effectiveMediaURL = resolvedLocalURL
        } else {
            effectiveMediaURL = mediaURL
        }

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: effectiveMediaURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        if let (cgImg, _) = try? await generator.image(at: CMTime(seconds: 8, preferredTimescale: 600)) {
            let img = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            ArtworkImageCache.shared.store(img, for: cacheKey)
            return img
        }

        guard !Task.isCancelled else { return nil }
        let mediaPath = effectiveMediaURL.path
        let kernelCG: CGImage? = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: mediaPath),
                  let unmanaged = dk_extract_video_thumbnail(mediaPath, 8.0) ?? dk_extract_video_thumbnail(mediaPath, 0.0) else {
                return nil
            }
            return unmanaged.takeRetainedValue()
        }.value

        if let kernelCG {
            let img = NSImage(cgImage: kernelCG, size: NSSize(width: kernelCG.width, height: kernelCG.height))
            ArtworkImageCache.shared.store(img, for: cacheKey)
            return img
        }
        return nil
    }
}

private struct FolderVideoMeta {
    let video: LocalVideoFileInfo
    let videoURL: URL
    let thumbURL: URL
    let cacheToken: String
    let progress: Double
    let isWatched: Bool
    let isInProgress: Bool
    let matchingOffline: DownloadEntry?
}

// MARK: - Folder Browser Header & Content

extension FilesModuleView {
    private var breadcrumbFolders: [LocalMediaFolder] {
        var chain: [LocalMediaFolder] = []
        if let root = appState.browsingFolder { chain.append(root) }
        chain.append(contentsOf: folderNavStack)
        return chain
    }

    func folderDetailHeader(_ folder: LocalMediaFolder) -> some View {
        let isRootStoredFolder = folderNavStack.isEmpty && visibleLocalFolders.contains(where: { $0.id == folder.id })
        let isDefault = folder.id.uuidString == appState.defaultFilesFolderId

        return HStack(alignment: .center, spacing: 8) {
            if appState.isSidebarCollapsed {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { appState.isSidebarCollapsed = false }
                } label: {
                    DonbyToolbarCircleView(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .focusable(false)
                .padding(.leading, appState.collapsedSidebarLeadingPadding)
            }

            Button {
                if !folderNavStack.isEmpty { folderNavStack.removeLast() } else { appState.browsingFolder = nil }
                folderSearchQuery = ""
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.t("common.back", "返回")).font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .donbyLiquidGlassCapsule()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button {
                        folderNavStack = []
                        appState.browsingFolder = nil
                        folderSearchQuery = ""
                    } label: {
                        Text(L10n.t("files.browser.label.001", "文件"))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    ForEach(Array(breadcrumbFolders.enumerated()), id: \.element.path) { index, crumb in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.6))

                        let isLast = (index == breadcrumbFolders.count - 1)
                        Button {
                            guard !isLast else { return }
                            folderNavStack = index == 0 ? [] : Array(folderNavStack.prefix(index))
                            folderSearchQuery = ""
                        } label: {
                            Text(crumb.name)
                                .font(.system(size: 13.5, weight: isLast ? .bold : .medium))
                                .foregroundStyle(isLast ? DonbyGlassPalette.primaryText(isLight: appState.isLightMode) : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isLast)
                    }
                }
            }
            .frame(minWidth: 70, maxWidth: .infinity, alignment: .leading)

            DonbySearchPillField(placeholder: L10n.t("files.browser.placeholder.002", "筛选"), text: $folderSearchQuery, width: 145)

            DonbyGlassMenuPicker(
                options: FilesSortField.allCases,
                selection: $sortField,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                width: 92,
                height: 30,
                title: { $0.localizedTitle }
            )

            HStack(spacing: 6) {
                ToolbarVectorButton(tooltip: sortAscending ? L10n.t("files.browser.text.004", "升序排列") : L10n.t("files.browser.text.003", "降序排列")) {
                    sortAscending.toggle()
                } icon: { hovered in
                    Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hovered ? appState.accentColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                }

                ToolbarVectorButton(tooltip: browserLayout == .grid ? L10n.t("files.browser.text.006", "切换为列表视图") : L10n.t("files.browser.text.005", "切换为网格视图")) {
                    browserLayoutRaw = (browserLayout == .grid ? FilesBrowserLayout.list : .grid).rawValue
                } icon: { hovered in
                    let tint = hovered ? appState.accentColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode)
                    if browserLayout == .grid {
                        Image(systemName: "list.bullet").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(tint)
                    } else {
                        GridWallVectorIcon(size: 13.5, color: tint)
                    }
                }

                ToolbarVectorButton(tooltip: L10n.t("files.browser.text.007", "刷新当前目录")) {
                    refreshNonce &+= 1
                } icon: { hovered in
                    RefreshVectorIcon(size: 14, color: hovered ? appState.accentColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode), isSpinning: isRefreshing)
                }

                let isAccessible = folderScanByPath[folder.path]?.isAccessible ?? (folderSummaryById[folder.id]?.isAccessible ?? true)
                if isRootStoredFolder || isAccessible {
                    LiquidGlassCircleMenu(systemImage: "ellipsis", size: 32, tooltip: L10n.t("files.browser.text.008", "目录操作")) {
                        if isRootStoredFolder {
                            Button { appState.setPresetDefaultFolder(id: folder.id) } label: {
                                Label(isDefault ? L10n.t("files.browser.text.010", "取消默认打开") : L10n.t("files.browser.text.009", "设为默认打开"), systemImage: isDefault ? "star.slash" : "star.fill")
                            }
                            Button { openRelocateFolderDialog(for: folder) } label: {
                                Label(L10n.t("files.browser.label.011", "重新指定位置..."), systemImage: "folder.badge.gearshape")
                            }
                            if isAccessible { Divider() }
                        }
                        if isAccessible {
                            Button { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) } label: {
                                Label(L10n.t("files.browser.label.012", "在访达中显示"), systemImage: "folder")
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .frame(height: 54)
    }

    func folderDetailContent(_ folder: LocalMediaFolder) -> some View {
        let scan = folderScanByPath[folder.path]
        let query = folderSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let subfolders = (scan?.subfolders ?? []).filter { query.isEmpty || $0.name.lowercased().contains(query) }
        let orderedSubfolders = sortAscending ? subfolders : Array(subfolders.reversed())
        let videos = sortedVideos((scan?.videos ?? []).filter { query.isEmpty || $0.name.lowercased().contains(query) })

        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if scan == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("files.browser.label.013", "正在读取目录...")).font(.system(size: 13)).foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else if scan?.isAccessible == false {
                    inaccessibleFolderView(folder)
                } else if orderedSubfolders.isEmpty && videos.isEmpty {
                    VStack(spacing: 12) {
                        Text(query.isEmpty ? L10n.t("files.browser.text.015", "此文件夹内没有子目录或视频文件") : L10n.f("files.browser.text.014", "没有匹配“%@”的内容", "\(folderSearchQuery)"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        if !query.isEmpty {
                            Button { folderSearchQuery = "" } label: {
                                Text(L10n.t("files.browser.label.016", "清空筛选"))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(appState.accentColor)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .donbyLiquidGlassCapsule()
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else {
                    if !orderedSubfolders.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.f("files.browser.label.017", "子目录 (%@)", "\(orderedSubfolders.count)"))
                                .font(.system(size: 13.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                            if browserLayout == .list {
                                LazyVStack(spacing: 6) {
                                    ForEach(orderedSubfolders, id: \.path) { subfolderListRow($0) }
                                }
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
                                    ForEach(orderedSubfolders, id: \.path) { subfolderNavigationCard($0) }
                                }
                            }
                        }
                    }

                    if !videos.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.f("files.browser.label.018", "视频文件 (%@)", "\(videos.count)"))
                                .font(.system(size: 13.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                            if browserLayout == .list {
                                LazyVStack(spacing: 6) {
                                    ForEach(videos) { folderVideoListRow(makeVideoMeta(for: $0)) }
                                }
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], spacing: 14) {
                                    ForEach(videos) { folderVideoGridCard(makeVideoMeta(for: $0)) }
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

    private func inaccessibleFolderView(_ folder: LocalMediaFolder) -> some View {
        let isRootFolder = folderNavStack.isEmpty && visibleLocalFolders.contains(where: { $0.id == folder.id })
        return VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Color(red: 0.92, green: 0.28, blue: 0.28))
            Text(L10n.t("files.browser.label.019", "目录不可用"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Text(shortenedPath(folder.path))
                .font(.system(size: 12))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 10) {
                if isRootFolder {
                    Button { openRelocateFolderDialog(for: folder) } label: {
                        Text(L10n.t("files.browser.label.011", "重新指定位置..."))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(appState.accentTextColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule(style: .continuous).fill(appState.accentColor))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    folderGlassCapsuleButton(L10n.t("files.browser.action.020", "移出列表")) { appState.removeLocalFolder(id: folder.id) }
                } else {
                    folderGlassCapsuleButton(L10n.t("common.retry", "重试")) { refreshNonce &+= 1 }
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }

    private func folderGlassCapsuleButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .donbyLiquidGlassCapsule()
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sortedVideos(_ videos: [LocalVideoFileInfo]) -> [LocalVideoFileInfo] {
        videos.sorted { lhs, rhs in
            let asc: Bool
            switch sortField {
            case .name:
                asc = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .modifiedDate:
                asc = lhs.modifiedDate == rhs.modifiedDate
                    ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    : lhs.modifiedDate < rhs.modifiedDate
            case .fileSize:
                asc = lhs.fileSizeBytes == rhs.fileSizeBytes
                    ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    : lhs.fileSizeBytes < rhs.fileSizeBytes
            }
            return sortAscending ? asc : !asc
        }
    }

    // MARK: - Subfolder Cards & Rows

    private func subfolderNavigationCard(_ subfolder: LocalMediaFolder) -> some View {
        let posterFile = URL(fileURLWithPath: subfolder.path).appendingPathComponent("poster.jpg")
        return Button {
            folderNavStack.append(subfolder)
            folderSearchQuery = ""
        } label: {
            HStack(spacing: 12) {
                LocalFileThumbView(
                    mediaURL: URL(fileURLWithPath: subfolder.path),
                    sidecarURL: posterFile,
                    cacheToken: "dir|\(subfolder.path)",
                    isVideo: false,
                    width: 40,
                    height: 44,
                    cornerRadius: 7
                ) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                            .frame(width: 40, height: 40)
                        FolderVectorIcon(size: 18, color: appState.accentColor)
                    }
                }
                Text(subfolder.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            .padding(11)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.65))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(subfolder.name)
        .contextMenu { subfolderContextMenu(subfolder) }
    }

    private func subfolderListRow(_ subfolder: LocalMediaFolder) -> some View {
        Button {
            folderNavStack.append(subfolder)
            folderSearchQuery = ""
        } label: {
            HStack(spacing: 12) {
                FolderVectorIcon(size: 16, color: appState.accentColor).frame(width: 24)
                Text(subfolder.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(subfolder.name)
        .contextMenu { subfolderContextMenu(subfolder) }
    }

    @ViewBuilder
    private func subfolderContextMenu(_ subfolder: LocalMediaFolder) -> some View {
        Button {
            folderNavStack.append(subfolder)
            folderSearchQuery = ""
        } label: {
            Label(L10n.t("files.browser.label.021", "打开目录"), systemImage: "folder")
        }
        Button {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: subfolder.path)
        } label: {
            Label(L10n.t("files.browser.label.012", "在访达中显示"), systemImage: "arrow.up.forward.app")
        }
    }

    // MARK: - Video Grid Cards & List Rows

    private func makeVideoMeta(for video: LocalVideoFileInfo) -> FolderVideoMeta {
        let videoURL = URL(fileURLWithPath: video.path)
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let thumbURL = videoURL.deletingLastPathComponent().appendingPathComponent("\(stem)-thumb.jpg")
        let cacheToken = "\(video.path)|\(Int64(video.modifiedDate.timeIntervalSince1970))"
        let progress = watchRecord(forLocalPath: video.path)?.progressRatio ?? 0
        return FolderVideoMeta(
            video: video,
            videoURL: videoURL,
            thumbURL: thumbURL,
            cacheToken: cacheToken,
            progress: progress,
            isWatched: progress >= 0.92,
            isInProgress: progress > 0 && progress < 0.92,
            matchingOffline: completedDownloadByVideoPath[video.path]
        )
    }

    private func videoThumbnail(meta: FolderVideoMeta, width: CGFloat?, height: CGFloat, cornerRadius: CGFloat, iconSize: CGFloat) -> some View {
        LocalFileThumbView(
            mediaURL: meta.videoURL,
            sidecarURL: meta.thumbURL,
            cacheToken: meta.cacheToken,
            isVideo: true,
            width: width,
            height: height,
            cornerRadius: cornerRadius
        ) {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(appState.isLightMode ? Color.black.opacity(0.06) : Color.white.opacity(0.08))
                    .frame(width: width, height: height)
                    .frame(maxWidth: width == nil ? .infinity : nil)
                PlayVectorIcon(size: iconSize, color: appState.isLightMode ? Color(white: 0.35) : Color(white: 0.80))
            }
        }
    }

    private func folderVideoGridCard(_ meta: FolderVideoMeta) -> some View {
        Button {
            playLocalVideo(url: meta.videoURL, title: meta.video.name, fromBeginning: false)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    videoThumbnail(meta: meta, width: nil, height: 132, cornerRadius: 8, iconSize: 22)

                    if meta.isWatched {
                        VStack {
                            HStack { Spacer(); DonbyWatchedBadgeView(size: 19).padding(6) }
                            Spacer()
                        }
                    } else if meta.isInProgress {
                        VStack {
                            Spacer()
                            FractionalProgressBar(
                                fraction: meta.progress,
                                color: appState.overlayAccentColor,
                                height: 3,
                                trackColor: Color.white.opacity(0.24)
                            )
                            .padding(.horizontal, 6)
                            .padding(.bottom, 6)
                        }
                    }
                }
                .frame(height: 132)

                VStack(alignment: .leading, spacing: 3) {
                    Text(meta.video.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Text(meta.video.fileExtension)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        Text("·").foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        Text(formatByteCount(meta.video.fileSizeBytes))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        if meta.isInProgress {
                            Text("· \(Int(meta.progress * 100))%")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(appState.accentColor)
                        } else if meta.matchingOffline != nil {
                            Text(L10n.t("files.browser.label.022", "· 离线"))
                                .font(.system(size: 11))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        }
                        Spacer()
                    }
                }
            }
            .padding(10)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.65))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(meta.video.name)
        .contextMenu { videoContextMenu(for: meta) }
    }

    private func folderVideoListRow(_ meta: FolderVideoMeta) -> some View {
        Button {
            playLocalVideo(url: meta.videoURL, title: meta.video.name, fromBeginning: false)
        } label: {
            HStack(spacing: 12) {
                videoThumbnail(meta: meta, width: 64, height: 36, cornerRadius: 6, iconSize: 13)

                VStack(alignment: .leading, spacing: 4) {
                    Text(meta.video.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if meta.isInProgress {
                        FractionalProgressBar(
                            fraction: meta.progress,
                            color: appState.accentColor,
                            height: 2.5,
                            trackColor: appState.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
                        )
                        .frame(maxWidth: 220)
                    }
                }

                Spacer(minLength: 12)

                if meta.isWatched {
                    DonbyWatchedBadgeView(size: 17)
                } else if meta.isInProgress {
                    Text("\(Int(meta.progress * 100))%").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(appState.accentColor)
                }
                Text(meta.video.fileExtension).font(.system(size: 10, weight: .semibold)).foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)).frame(width: 40, alignment: .trailing)
                Text(formatByteCount(meta.video.fileSizeBytes)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)).frame(width: 68, alignment: .trailing)
                Text(formatModifiedDate(meta.video.modifiedDate)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)).frame(width: 90, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(meta.video.name)
        .contextMenu { videoContextMenu(for: meta) }
    }

    @ViewBuilder
    private func videoContextMenu(for meta: FolderVideoMeta) -> some View {
        Button {
            playLocalVideo(url: meta.videoURL, title: meta.video.name, fromBeginning: false)
        } label: {
            Label(meta.isInProgress ? L10n.f("files.browser.text.023", "继续播放 (%@%%)", "\(Int(meta.progress * 100))") : L10n.t("common.play", "播放"), systemImage: "play.fill")
        }
        if meta.progress > 0 {
            Button {
                playLocalVideo(url: meta.videoURL, title: meta.video.name, fromBeginning: true)
            } label: {
                Label(L10n.t("files.browser.label.024", "从头播放"), systemImage: "backward.end.fill")
            }
        }
        if let offlineEntry = meta.matchingOffline {
            Button {
                appState.openDetail(for: offlineEntry.hydratedItemSnapshot, serverId: offlineEntry.serverId)
            } label: {
                Label(L10n.t("files.browser.label.025", "查看详情与字幕"), systemImage: "info.circle")
            }
        }
        Divider()
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([meta.videoURL])
        } label: {
            Label(L10n.t("files.browser.label.012", "在访达中显示"), systemImage: "folder")
        }
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(meta.video.path, forType: .string)
            appState.showToast(L10n.t("files.browser.toast.026", "已复制文件路径"), icon: "doc.on.doc.fill")
        } label: {
            Label(L10n.t("files.browser.label.027", "复制路径"), systemImage: "doc.on.doc")
        }
    }
}
