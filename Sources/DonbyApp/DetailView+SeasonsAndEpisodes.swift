import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

extension DetailView {
    private var episodeSegments: [EpisodeSegment] {
        EpisodeSegmenter.segments(for: episodes)
    }

    private var focusedEpisodeSegmentIndex: Int? {
        EpisodeSegmenter.segmentIndex(
            containingEpisodeId: focusedEpisodeId ?? episodes.first?.id,
            in: episodes,
            segments: episodeSegments
        )
    }

    private var activeEpisodeSegmentIndex: Int? {
        let segs = episodeSegments
        guard !segs.isEmpty else { return nil }
        if let selected = selectedEpisodeSegmentIndex, segs.indices.contains(selected) { return selected }
        return focusedEpisodeSegmentIndex ?? 0
    }

    var episodesSection: some View {
        let segs = episodeSegments
        let activeSegIdx = activeEpisodeSegmentIndex
        let focusedSegIdx = focusedEpisodeSegmentIndex
        let displayedEpisodes: [EmbyItem] = (activeSegIdx.flatMap { segs.indices.contains($0) ? Array(segs[$0].slice(from: episodes)) : nil }) ?? episodes

        return VStack(alignment: .leading, spacing: 10) {
            // Episodes Section Header: [ Season Picker ] [ Segment Picker ] ... [ <- -> ]
            HStack(spacing: 12) {
                Menu {
                    if seasons.count > 1 {
                        ForEach(Array(seasons.enumerated()), id: \.element.id) { idx, season in
                            let sNum = season.indexNumber ?? (idx + 1)
                            Button {
                                triggerSeasonLoad(season, seasonNumber: sNum)
                            } label: {
                                if selectedSeasonIndex == sNum {
                                    Label(season.name, systemImage: "checkmark")
                                } else {
                                    Text(season.name)
                                }
                            }
                        }
                    } else {
                        Button(L10n.t("detail.episodes.action.001", "第 1 季 (当前)")) {}
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(item.isSeries ? L10n.f("detail.episodes.text.003", "第 %@ 季", "\(selectedSeasonIndex)") : L10n.t("detail.episodes.text.002", "选集列表"))
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                    .padding(.vertical, 4)
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)

                if !segs.isEmpty, let activeSegIdx, segs.indices.contains(activeSegIdx) {
                    Menu {
                        ForEach(segs) { seg in
                            Button {
                                selectedEpisodeSegmentIndex = seg.id
                            } label: {
                                if seg.id == activeSegIdx {
                                    Label(seg.label, systemImage: "checkmark")
                                } else {
                                    Text(seg.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(segs[activeSegIdx].label)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            Text("/ \(episodes.count)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                        .overlay(
                            Capsule()
                                .strokeBorder(DonbyGlassPalette.cardBorder(for: appState.surfaceStyle), lineWidth: 0.5)
                        )
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                }

                Spacer()

                HStack(spacing: 10) {
                    Button {
                        scrollEpisodes(direction: -1)
                    } label: {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        scrollEpisodes(direction: 1)
                    } label: {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 28)

            if !segs.isEmpty, let activeSegIdx {
                episodeSegmentStrip(
                    segments: segs,
                    activeIndex: activeSegIdx,
                    focusedIndex: focusedSegIdx
                )
            }

            if episodes.isEmpty {
                if isLoadingDetails || isLoadingSeasonEpisodes {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 16) {
                            ForEach(0..<4, id: \.self) { _ in
                                VStack(alignment: .leading, spacing: 8) {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                                        .frame(width: 256, height: 144)
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                                        .frame(width: 140, height: 14)
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                                        .frame(width: 96, height: 12)
                                }
                                .frame(width: 256)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 14)
                    }
                    .frame(height: 214)
                } else if let errMsg = detailLoadError {
                    detailErrorBanner(message: errMsg)
                        .padding(.horizontal, 28)
                        .frame(minHeight: 214, alignment: .center)
                } else {
                    HStack(spacing: 12) {
                        Text(L10n.t("detail.episodes.label.004", "暂无分季剧集"))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Button {
                            detailRefreshToken &+= 1
                        } label: {
                            Text(L10n.t("common.retry", "重试"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(minHeight: 24)
                                .donbyLiquidGlassCapsule()
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 28)
                    .frame(height: 214, alignment: .leading)
                }
            } else {
                let statusMap = buildEpisodeStatusMap(for: displayedEpisodes)
                ScrollViewReader { proxy in
                    ZStack(alignment: .leading) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(displayedEpisodes) { ep in
                                let isSelected = (ep.id == (focusedEpisodeId ?? episodes.first?.id))
                                episodeCardItem(ep, isSelected: isSelected, status: statusMap[ep.id])
                                    .id(ep.id)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 14)
                    }

                    // Floating < and > glass buttons on the carousel
                    HStack {
                        if (currentFocusedIndex ?? 0) > 0 {
                            Button {
                                scrollEpisodes(direction: -1)
                            } label: {
                                ZStack {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(appState.isLightMode ? Color(red: 0.12, green: 0.12, blue: 0.14) : .white)
                                }
                                .frame(width: 32, height: 32)
                                .donbyLiquidGlassCapsule()
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 14)
                        }

                        Spacer()

                        if (currentFocusedIndex ?? 0) < episodes.count - 1 {
                            Button {
                                scrollEpisodes(direction: 1)
                            } label: {
                                ZStack {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(appState.isLightMode ? Color(red: 0.12, green: 0.12, blue: 0.14) : .white)
                                }
                                .frame(width: 32, height: 32)
                                .donbyLiquidGlassCapsule()
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 14)
                        }
                    }
                    }
                    .onAppear {
                        let target = (focusedEpisodeId ?? episodes.first?.id)
                        let scrollId = displayedEpisodes.contains(where: { $0.id == target }) ? target : displayedEpisodes.first?.id
                        if let scrollId {
                            DispatchQueue.main.async {
                                proxy.scrollTo(scrollId, anchor: .center)
                            }
                        }
                    }
                    .donbyOnChange(of: focusedEpisodeId) { newId in
                        if let newId {
                            if let segIdx = EpisodeSegmenter.segmentIndex(
                                containingEpisodeId: newId,
                                in: episodes,
                                segments: episodeSegments
                            ), selectedEpisodeSegmentIndex != nil, selectedEpisodeSegmentIndex != segIdx {
                                selectedEpisodeSegmentIndex = segIdx
                            }
                            DispatchQueue.main.async {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(newId, anchor: .center)
                                }
                            }
                            if let focusedEp = episodes.first(where: { $0.id == newId }) {
                                stageHoveredOrFocusedEpisode(focusedEp)
                            }
                        }
                    }
                    .donbyOnChange(of: activeSegIdx) { newSegIdx in
                        let currentSlice: [EmbyItem] = (newSegIdx.flatMap { episodeSegments.indices.contains($0) ? Array(episodeSegments[$0].slice(from: episodes)) : nil }) ?? episodes
                        let targetId = focusedEpisodeId ?? episodes.first?.id
                        if let targetId, currentSlice.contains(where: { $0.id == targetId }) {
                            DispatchQueue.main.async {
                                withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(targetId, anchor: .center) }
                            }
                        } else if let firstId = currentSlice.first?.id {
                            DispatchQueue.main.async { proxy.scrollTo(firstId, anchor: .leading) }
                        }
                    }
                    .donbyOnChange(of: episodes.map(\.id)) { _ in
                        selectedEpisodeSegmentIndex = nil
                        if let target = focusedEpisodeId ?? episodes.first?.id {
                            DispatchQueue.main.async {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(target, anchor: .center)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func episodeSegmentStrip(
        segments: [EpisodeSegment],
        activeIndex: Int,
        focusedIndex: Int?
    ) -> some View {
        let isLight = appState.isLightMode
        let activeFill = isLight ? Color(red: 0.12, green: 0.12, blue: 0.14) : Color.white
        let activeText = isLight ? Color.white : Color(red: 0.08, green: 0.08, blue: 0.10)
        let inactiveFill = DonbyGlassPalette.cardBackground(for: appState.surfaceStyle)
        let inactiveBorder = DonbyGlassPalette.cardBorder(for: appState.surfaceStyle)
        let inactiveText = DonbyGlassPalette.secondaryText(isLight: isLight)

        ScrollViewReader { segProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(segments) { seg in
                        let isActive = seg.id == activeIndex
                        let containsFocus = (focusedIndex == seg.id) && !isActive
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                selectedEpisodeSegmentIndex = seg.id
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if containsFocus {
                                    Circle()
                                        .fill(DonbyGlassPalette.primaryText(isLight: isLight))
                                        .frame(width: 4.5, height: 4.5)
                                }
                                Text(seg.label)
                                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium, design: .monospaced))
                                    .foregroundStyle(isActive ? activeText : inactiveText)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(isActive ? activeFill : inactiveFill)
                            .overlay(
                                Capsule()
                                    .strokeBorder(isActive ? Color.clear : inactiveBorder, lineWidth: 0.5)
                            )
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(seg.id)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 2)
            }
            .onAppear {
                DispatchQueue.main.async {
                    segProxy.scrollTo(activeIndex, anchor: .center)
                }
            }
            .donbyOnChange(of: activeIndex) { newIdx in
                withAnimation(.easeInOut(duration: 0.2)) {
                    segProxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }

    private var currentFocusedIndex: Int? {
        let targetId = focusedEpisodeId ?? episodes.first?.id
        return episodes.firstIndex(where: { $0.id == targetId })
    }

    private func scrollEpisodes(direction: Int) {
        guard !episodes.isEmpty else { return }
        let cur = currentFocusedIndex ?? 0
        let nextIdx = max(0, min(episodes.count - 1, cur + direction))
        let nextEp = episodes[nextIdx]
        userDidPickEpisodeLocally = true
        focusedEpisodeId = nextEp.id
        if let segIdx = EpisodeSegmenter.segmentIndex(
            containingEpisodeId: nextEp.id,
            in: episodes,
            segments: episodeSegments
        ) {
            selectedEpisodeSegmentIndex = segIdx
        }
        appState.rememberDetailFocusedEpisode(
            seriesKey: detailSeriesKey,
            seasonNumber: nextEp.parentIndexNumber ?? selectedSeasonIndex,
            episodeId: nextEp.id
        )
    }

    private struct EpisodeCardStatus {
        let downloadEntry: DownloadEntry?
        let isWatched: Bool
        let cachedSummary: CachedMediaSummary?
    }

    private func buildEpisodeStatusMap(for eps: [EmbyItem]) -> [String: EpisodeCardStatus] {
        let serverId = effectiveDetailServer?.id
        var downloadByItemId: [String: DownloadEntry] = [:]
        if let serverId {
            for entry in DonbyDownloadManager.shared.entries where entry.serverId == serverId {
                if entry.status == .completed && !DonbyDownloadManager.shared.isBackingFileMissing(for: entry) {
                    downloadByItemId[entry.itemId] = entry
                } else if (entry.status == .downloading || entry.status == .queued),
                          downloadByItemId[entry.itemId] == nil {
                    downloadByItemId[entry.itemId] = entry
                }
            }
        }

        var firstRatioByItemId: [String: Double] = [:]
        var firstRatioByLocalPath: [String: Double] = [:]
        for rec in appState.watchHistoryStore.watchHistory {
            if let eid = rec.embyItemId, firstRatioByItemId[eid] == nil {
                firstRatioByItemId[eid] = rec.progressRatio
            }
            if let lp = rec.streamURLString, !lp.isEmpty {
                let norm = lp.hasPrefix("file://") ? (URL(string: lp)?.path ?? lp) : lp
                if firstRatioByLocalPath[norm] == nil {
                    firstRatioByLocalPath[norm] = rec.progressRatio
                }
            }
        }

        var cachedByItemId: [String: CachedMediaSummary] = [:]
        if let serverId {
            for summary in cachedUnpinnedAssets where summary.serverId == serverId {
                if let itemId = summary.itemId, cachedByItemId[itemId] == nil {
                    cachedByItemId[itemId] = summary
                }
            }
        }

        var result: [String: EpisodeCardStatus] = [:]
        result.reserveCapacity(eps.count)
        for ep in eps {
            let dlEntry = downloadByItemId[ep.id]
            let isDlDone = dlEntry?.status == .completed
            let isDlActive = dlEntry?.status == .downloading || dlEntry?.status == .queued

            let watched: Bool = {
                if ep.userData?.played == true || ep.progressFraction >= 0.90 { return true }
                if let snap = dlEntry?.itemSnapshot,
                   snap.userData?.played == true || snap.progressFraction >= 0.90 {
                    return true
                }
                if let r = firstRatioByItemId[ep.id] { return r >= 0.90 }
                if let lp = dlEntry?.localVideoFilePath, !lp.isEmpty,
                   let r = firstRatioByLocalPath[lp] {
                    return r >= 0.90
                }
                return false
            }()

            let cached = (!isDlDone && !isDlActive) ? cachedByItemId[ep.id] : nil
            result[ep.id] = EpisodeCardStatus(
                downloadEntry: dlEntry,
                isWatched: watched,
                cachedSummary: cached
            )
        }
        return result
    }

    private func episodeCardItem(_ ep: EmbyItem, isSelected: Bool, status: EpisodeCardStatus?) -> some View {
        let epDownloadEntry = status?.downloadEntry
        let isEpDownloaded = (epDownloadEntry?.status == .completed)
        let isEpDownloading = (epDownloadEntry?.status == .downloading || epDownloadEntry?.status == .queued)
        let isEpWatched = status?.isWatched ?? (ep.userData?.played == true || ep.progressFraction >= 0.90)
        let epCachedSummary = status?.cachedSummary

        return VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                MediaArtworkView(server: effectiveDetailServer, item: ep, kind: .thumb, maxWidth: 560)
                    .frame(width: 256, height: 144)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.40)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                // Badges overlay
                VStack {
                    HStack(spacing: 6) {
                        if let code = ep.episodeCodeString {
                            Text(code)
                                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.70))
                                .clipShape(Capsule())
                        }
                        if isEpDownloaded {
                            DonbyDownloadedBadgePill(
                                text: L10n.t("detail.episodes.text.005", "已下载"),
                                isCompleted: true,
                                accentColor: appState.overlayAccentColor,
                                fontSize: 9.5
                            )
                        } else if isEpDownloading, let entry = epDownloadEntry {
                            DonbyDownloadedBadgePill(
                                text: String(format: "%.0f%%", entry.progressFraction * 100),
                                isCompleted: false,
                                accentColor: appState.overlayAccentColor,
                                fontSize: 9.5
                            )
                        }
                        Spacer()
                        if isEpWatched {
                            DonbyWatchedBadgeView(size: 19)
                        }
                        if let duration = ep.runtimeMinutesString {
                            Text(duration)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.70))
                                .clipShape(Capsule())
                        }
                    }
                    .padding(8)

                    Spacer()

                    // Theme-aware progress line at bottom
                    if ep.progressFraction > 0 {
                        FractionalProgressBar(
                            fraction: ep.progressFraction,
                            color: appState.isMonochromeTheme ? .white : appState.accentColor,
                            height: 3,
                            trackColor: Color.white.opacity(0.35)
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                    }
                }
            }
            .frame(width: 256, height: 144)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? (appState.isLightMode ? appState.accentColor : Color.white)
                            : (appState.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.08)),
                        lineWidth: isSelected ? 2.2 : 0.75
                    )
            )
            .contentShape(Rectangle())
            .onHover { isHovering in
                if isHovering {
                    stageHoveredOrFocusedEpisode(ep)
                }
            }
            .onTapGesture {
                userDidPickEpisodeLocally = true
                focusedEpisodeId = ep.id
                appState.rememberDetailFocusedEpisode(
                    seriesKey: detailSeriesKey,
                    seasonNumber: ep.parentIndexNumber ?? selectedSeasonIndex,
                    episodeId: ep.id
                )
                let targetEp = ((ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep).withOriginalTitleFallback(item.originalTitle)
                let targetServer = effectiveDetailServer
                Task {
                    await appState.startPlayback(
                        item: targetEp,
                        episodesQueue: episodes,
                        audioStreamIndex: selectedAudioIndex,
                        subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                        subtitleExplicitlyOff: didUserDisableSubtitle,
                        serverOverride: targetServer
                    )
                }
            }
            .contextMenu {
                Button {
                    userDidPickEpisodeLocally = true
                    focusedEpisodeId = ep.id
                    appState.rememberDetailFocusedEpisode(
                        seriesKey: detailSeriesKey,
                        seasonNumber: ep.parentIndexNumber ?? selectedSeasonIndex,
                        episodeId: ep.id
                    )
                    let targetEp = ((ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep).withOriginalTitleFallback(item.originalTitle)
                    let targetServer = effectiveDetailServer
                    Task {
                        await appState.startPlayback(
                            item: targetEp,
                            episodesQueue: episodes,
                            audioStreamIndex: selectedAudioIndex,
                            subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                            subtitleExplicitlyOff: didUserDisableSubtitle,
                            serverOverride: targetServer
                        )
                    }
                } label: {
                    Label(isEpDownloaded ? L10n.t("detail.episodes.text.007", "离线播放本集") : L10n.t("detail.episodes.text.006", "立即播放"), systemImage: "play.fill")
                }

                if isEpDownloaded, let doneEntry = epDownloadEntry {
                    if let videoPath = doneEntry.localVideoFilePath, !videoPath.isEmpty {
                        Button {
                            if FileManager.default.fileExists(atPath: videoPath) {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: videoPath)])
                            } else {
                                appState.showToast(L10n.t("detail.episodes.toast.008", "本地文件不存在或已被移动"), icon: "exclamationmark.triangle.fill", isError: true)
                            }
                        } label: {
                            Label(L10n.t("detail.episodes.label.009", "在访达中显示视频文件"), systemImage: "folder")
                        }
                    }
                    Button(role: .destructive) {
                        guard let srvId = effectiveDetailServer?.id, doneEntry.serverId == srvId else { return }
                        DonbyDownloadManager.shared.removeDownload(assetKey: doneEntry.assetKey)
                    } label: {
                        Label(L10n.t("detail.episodes.label.010", "删除本地离线文件"), systemImage: "trash")
                    }
                } else if !isEpDownloading, let srv = effectiveDetailServer, !srv.host.isEmpty {
                    let targetEp = ((ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep).withOriginalTitleFallback(item.originalTitle)
                    Button {
                        Task {
                            await appState.enqueueDownload(
                                server: srv,
                                item: targetEp,
                                seriesItemHint: item
                            )
                        }
                    } label: {
                        if let cached = epCachedSummary {
                            Label(String(format: L10n.t("detail.episodes.text.011", "下载此集 (已缓存 %.0f%%)"), cached.progressFraction * 100), systemImage: "arrow.down.circle")
                        } else {
                            Label(L10n.t("detail.episodes.label.012", "下载此集"), systemImage: "arrow.down.circle")
                        }
                    }
                }
            }

            // Bottom title row: Primary title, subtitle, direct download action, and (i) info button
            HStack(alignment: .center, spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ep.seriesName ?? item.name)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .lineLimit(1)

                    Text(ep.name)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                }

                Spacer()

                if let srv = effectiveDetailServer, !srv.host.isEmpty {
                    if isEpDownloading {
                        Button {
                            appState.selectSidebarModule(.downloads)
                        } label: {
                            DownloadVectorIcon(
                                state: .active(progress: epDownloadEntry?.progressFraction ?? 0.08),
                                size: 13.5,
                                color: appState.lightSurfaceAccentColor
                            )
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("detail.hero.text.016", "已在下载队列等待"))
                    } else if !isEpDownloaded {
                        let targetEp = ((ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep)
                            .withOriginalTitleFallback(item.originalTitle)
                        Button {
                            Task {
                                await appState.enqueueDownload(
                                    server: srv,
                                    item: targetEp,
                                    seriesItemHint: item
                                )
                            }
                        } label: {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 15))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("detail.episodes.label.012", "下载此集"))
                    }
                }

                Button {
                    selectedEpisodeForInfo = ep
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(width: 256)
        }
        .frame(width: 256)
    }

    private static func localizedPersonSubtitle(for person: EmbyPerson) -> String? {
        if let role = person.role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
            return role
        }
        switch person.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "director": return L10n.t("detail.episodes.text.013", "导演")
        case "writer", "screenplay": return L10n.t("detail.episodes.text.014", "编剧")
        case "producer", "executive producer": return L10n.t("detail.episodes.text.015", "制片")
        case "composer": return L10n.t("detail.episodes.text.016", "配乐")
        case "gueststar", "guest star": return L10n.t("detail.episodes.text.017", "客串")
        default: return nil
        }
    }

    func castSection(people: [EmbyPerson]) -> some View {
        let fallbackServers = appState.loggedInServers
        let canOpenPerson = !fallbackServers.isEmpty || effectiveDetailServer != nil
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: L10n.t("detail.episodes.title.018", "演职人员"))
                .padding(.horizontal, 28)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(people.prefix(20)) { person in
                        let subtitle = Self.localizedPersonSubtitle(for: person)
                        if canOpenPerson {
                            Button {
                                appState.openPerson(person, sourceServer: effectiveDetailServer)
                            } label: {
                                castPersonCard(person: person, subtitle: subtitle, fallbackServers: fallbackServers)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.f("detail.episodes.help.019", "查看 %@ 在所有已登录服务器中的作品", "\(person.name)"))
                        } else {
                            castPersonCard(person: person, subtitle: subtitle, fallbackServers: fallbackServers)
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
            }
        }
    }

    private func castPersonCard(
        person: EmbyPerson,
        subtitle: String?,
        fallbackServers: [EmbyServerConfig]
    ) -> some View {
        VStack(spacing: 8) {
            PersonAvatarView(
                server: effectiveDetailServer,
                person: person,
                fallbackServers: fallbackServers,
                width: 78,
                height: 100,
                accentColor: appState.accentColor
            )

            VStack(spacing: 2) {
                Text(person.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)
                Text(subtitle ?? " ")
                    .font(.system(size: 11))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    .opacity(subtitle == nil ? 0 : 1)
                    .lineLimit(1)
            }
            .frame(width: 82)
        }
        .contentShape(Rectangle())
    }
}
