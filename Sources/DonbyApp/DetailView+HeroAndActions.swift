import SwiftUI
import DonbyCore
import DonbyNetwork

extension DetailView {
    func heroHeaderSection(heroHeight: CGFloat) -> some View {
        let style = appState.surfaceStyle
        let canvasCol = DonbyGlassPalette.solidCanvas(for: style)
        return ZStack(alignment: .bottomLeading) {
            // 1. Crisp top-aligned Backdrop Fanart (fixed heroHeight, zero dynamic zoom/rescaling on scroll)
            Group {
                if style.isFrosted {
                    MediaArtworkView(
                        server: effectiveDetailServer,
                        item: item,
                        kind: .backdrop,
                        maxWidth: 3840,
                        alignment: .top
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: heroHeight)
                    .clipped()
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: 0.48),
                                .init(color: .black.opacity(0.68), location: 0.66),
                                .init(color: .black.opacity(0.22), location: 0.84),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    MediaArtworkView(
                        server: effectiveDetailServer,
                        item: item,
                        kind: .backdrop,
                        maxWidth: 3840,
                        alignment: .top
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: heroHeight)
                    .clipped()
                }
            }

            // 2. Silky Ambient Gradient Dissolve into Canvas (upper 46-50% completely clear & vivid)
            if !style.isFrosted {
                LinearGradient(
                    stops: appState.isLightMode ? [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.50),
                        .init(color: canvasCol.opacity(0.30), location: 0.66),
                        .init(color: canvasCol.opacity(0.82), location: 0.80),
                        .init(color: canvasCol.opacity(0.97), location: 0.92),
                        .init(color: canvasCol, location: 1.0)
                    ] : [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.46),
                        .init(color: canvasCol.opacity(0.26), location: 0.62),
                        .init(color: canvasCol.opacity(0.76), location: 0.76),
                        .init(color: canvasCol.opacity(0.96), location: 0.90),
                        .init(color: canvasCol, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: heroHeight)
                .allowsHitTesting(false)
            } else {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.48),
                        .init(color: (style.isLight ? Color.white : Color.black).opacity(0.22), location: 0.76),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: heroHeight)
                .allowsHitTesting(false)
            }

            // 3. Hero Metadata Content
            VStack(alignment: .leading, spacing: 0) {
                Spacer()

                // Hero Title + Actions + Metadata Row
                VStack(alignment: .leading, spacing: 14) {
                    ClearLogoHeaderView(
                        server: effectiveDetailServer,
                        item: item,
                        isLightMode: appState.isLightMode,
                        showTitle: item.isEpisode ? (item.seriesName ?? item.name) : item.name,
                        subtitle: heroSubtitle
                    )
                    .shadow(color: Color.black.opacity(appState.isLightMode ? 0.26 : 0.0), radius: 7, y: 2)
                    .frame(minHeight: 58, alignment: .bottomLeading)

                    HStack(alignment: .top, spacing: 28) {
                        // Left Column: Action Buttons (Stacked: Circle Buttons above Play Capsule + Centered 4x2 Ratings)
                        VStack(alignment: .leading, spacing: 12) {
                            // Circular action buttons row
                            HStack(alignment: .center, spacing: 11) {
                                LiquidGlassCircleButton(
                                    systemImage: "arrow.counterclockwise",
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.001", "从头开始播放")
                                ) {
                                    startPlaybackFromBeginning()
                                }

                                LiquidGlassCircleButton(
                                    systemImage: (item.userData?.played == true) ? "checkmark.circle.fill" : "checkmark",
                                    iconColor: (item.userData?.played == true) ? appState.lightSurfaceAccentColor : nil,
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.002", "标记已看 / 未看")
                                ) {
                                    let targetServer = effectiveDetailServer
                                    Task { item = await appState.togglePlayed(for: item, serverOverride: targetServer) }
                                }

                                LiquidGlassCircleButton(
                                    systemImage: (item.userData?.isFavorite == true) ? "heart.fill" : "heart",
                                    iconColor: (item.userData?.isFavorite == true) ? appState.lightSurfaceAccentColor : nil,
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.003", "加入 / 取消收藏")
                                ) {
                                    let targetServer = effectiveDetailServer
                                    Task { item = await appState.toggleFavorite(for: item, serverOverride: targetServer) }
                                }

                                LiquidGlassCircleButton(
                                    systemImage: "person.2",
                                    size: 38,
                                    tooltip: L10n.t("watchparty.entry.watch_together", "Watch Together")
                                ) {
                                    let targetServer = effectiveDetailServer
                                    let targetItem = heroResolvedPlayTarget
                                    WatchPartySessionManager.shared.bindAppState(appState)
                                    WatchPartySessionManager.shared.openLobby(
                                        tab: .create,
                                        item: targetItem,
                                        server: targetServer
                                    )
                                }

                                LiquidGlassCircleMenu(
                                    systemImage: "film.stack",
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.004", "选择资源版本")
                                ) {
                                    if let sources = item.mediaSources, !sources.isEmpty {
                                        ForEach(sources) { src in
                                            Button {
                                                selectedSourceId = src.id
                                            } label: {
                                                if src.id == selectedMediaSource?.id {
                                                    Label(src.displayVersionName, systemImage: "checkmark")
                                                } else {
                                                    Text(src.displayVersionName)
                                                }
                                            }
                                        }
                                    } else {
                                        Button(L10n.t("detail.hero.action.005", "原画版本 (默认)")) {}
                                    }
                                }

                                LiquidGlassCircleMenu(
                                    systemImage: "headphones",
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.006", "选择音频轨道")
                                ) {
                                    if !audioStreams.isEmpty {
                                        ForEach(audioStreams) { stream in
                                            Button {
                                                selectedAudioIndex = stream.index
                                            } label: {
                                                if stream.index == selectedAudioIndex {
                                                    Label(stream.readableLabel, systemImage: "checkmark")
                                                } else {
                                                    Text(stream.readableLabel)
                                                }
                                            }
                                        }
                                    } else {
                                        Button(L10n.t("detail.hero.action.007", "默认音轨")) {}
                                    }
                                }

                                LiquidGlassCircleMenu(
                                    systemImage: "bubble.left.and.bubble.right",
                                    size: 38,
                                    tooltip: L10n.t("detail.hero.text.008", "选择字幕语言")
                                ) {
                                    Button {
                                        didUserDisableSubtitle = true
                                        didUserSelectSubtitle = true
                                        selectedSubtitleIndex = nil
                                        if let srvId = effectiveDetailServer?.id ?? appState.activeServer?.id {
                                            appState.recordPrimarySubtitleChoice(
                                                serverId: srvId,
                                                item: item,
                                                preference: .disabled,
                                                updateGlobal: false
                                            )
                                        }
                                    } label: {
                                        if didUserDisableSubtitle {
                                            Label(L10n.t("detail.hero.label.009", "关闭字幕"), systemImage: "checkmark")
                                        } else {
                                            Text(L10n.t("detail.hero.label.009", "关闭字幕"))
                                        }
                                    }
                                    if !subtitleStreams.isEmpty {
                                        Divider()
                                        ForEach(subtitleStreams) { stream in
                                            Button {
                                                didUserDisableSubtitle = false
                                                didUserSelectSubtitle = true
                                                selectedSubtitleIndex = stream.index
                                                if let srvId = effectiveDetailServer?.id ?? appState.activeServer?.id {
                                                    appState.recordPrimarySubtitleChoice(
                                                        serverId: srvId,
                                                        item: item,
                                                        preference: SubtitleTrackPreference(
                                                            isDisabled: false,
                                                            language: stream.language,
                                                            titleHint: stream.readableLabel,
                                                            codec: stream.codec,
                                                            isExternal: stream.isExternal == true,
                                                            embyStreamIndex: stream.index
                                                        )
                                                    )
                                                }
                                            } label: {
                                                if stream.index == selectedSubtitleIndex {
                                                    Label(stream.readableLabel, systemImage: "checkmark")
                                                } else {
                                                    Text(stream.readableLabel)
                                                }
                                            }
                                        }
                                    }
                                }

                                detailDownloadButton
                            }

                            // Main Play Capsule + Centered 4x2 Ratings locked to the exact 8-circle bar width (381pt)
                            // Note: Must use fixed `.frame(width: 381)` (not `maxWidth:`) so the outer HStack's
                            // equal-split proposal never shrinks the ratings column below 223pt and forces 3 rows.
                            HStack(alignment: .center, spacing: 16) {
                                LiquidGlassCapsuleButton(
                                    title: mainPlayButtonTitle,
                                    systemImage: "play.fill",
                                    tint: nil,
                                    progressFraction: (item.isSeries ? (heroTargetEpisode?.progressFraction ?? item.progressFraction) : item.progressFraction),
                                    horizontalPadding: 22,
                                    verticalPadding: 11,
                                    fontSize: 13.5,
                                    minWidth: 142
                                ) {
                                    let playTarget = heroResolvedPlayTarget
                                    if playTarget.isEpisode {
                                        appState.rememberDetailFocusedEpisode(
                                            seriesKey: detailSeriesKey,
                                            seasonNumber: playTarget.parentIndexNumber ?? selectedSeasonIndex,
                                            episodeId: playTarget.id
                                        )
                                    }
                                    let targetServer = effectiveDetailServer
                                    Task {
                                        await appState.startPlayback(
                                            item: playTarget,
                                            episodesQueue: episodes,
                                            preferredSourceId: playTarget.id == item.id ? selectedSourceId : nil,
                                            audioStreamIndex: selectedAudioIndex,
                                            subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                                            subtitleExplicitlyOff: didUserDisableSubtitle,
                                            serverOverride: targetServer
                                        )
                                    }
                                }
                                .fixedSize()

                                HeroRatingBadgesRow(
                                    item: item,
                                    ratings: effectiveDetailRatings,
                                    isLightSurface: appState.isLightMode,
                                    fontSize: 11.2,
                                    iconHeight: 13,
                                    horizontalSpacing: 10.5,
                                    minHorizontalSpacing: 4.5,
                                    verticalSpacing: 5,
                                    itemSpacing: 3.5,
                                    maxColumnsPerRow: 4,
                                    rowAlignment: .center
                                )
                            }
                            .frame(width: 381, alignment: .leading)
                        }
                        .frame(width: 381, alignment: .leading)

                        // Right Column: Genres, Specs & Synopsis
                        VStack(alignment: .leading, spacing: 7) {
                            if (item.genres?.isEmpty == false) || heroDownloadedBadgeText != nil {
                                HStack(spacing: 8) {
                                    if let genres = item.genres, !genres.isEmpty {
                                        Text(genres.joined(separator: " · "))
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                    }

                                    if let dlSummary = heroDownloadedBadgeText {
                                        DonbyDownloadedBadgePill(
                                            text: dlSummary,
                                            isCompleted: observedDownloadIndex.completedItemIds.contains(item.id) || item.isSeries,
                                            accentColor: appState.overlayAccentColor,
                                            fontSize: 10.5
                                        )
                                    }
                                }
                            }

                            // Specs Line (e.g. 45 分钟 · 2026年11月2日 · 4K · 25FPS · 1.11 GB)
                            Text(specsSummaryLine)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .lineLimit(1)

                            // Synopsis Overview
                            if let overview = item.overview, !overview.isEmpty {
                                Text(overview)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                    .lineLimit(3)
                                    .frame(maxWidth: 580, alignment: .leading)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 14)
            }
        }
    }

    private var heroDownloadedBadgeText: String? {
        if item.isSeries {
            let cnt = observedDownloadIndex.downloadedCount(forSeries: item)
            return cnt > 0 ? L10n.f("detail.hero.text.011", "已下载 %@ 集", "\(cnt)") : nil
        }
        if observedDownloadIndex.completedItemIds.contains(item.id) {
            return L10n.t("detail.hero.text.012", "已下载")
        }
        if let prog = observedDownloadIndex.inProgressByItemId[item.id] {
            return String(format: L10n.t("detail.hero.text.013", "下载中 %.0f%%"), max(0, min(1, prog)) * 100)
        }
        return nil
    }

    var heroTargetEpisode: EmbyItem? {
        guard item.isSeries else { return nil }
        return episodes.first(where: { $0.id == focusedEpisodeId }) ?? episodes.first
    }

    var heroResolvedPlayTarget: EmbyItem {
        if item.isSeries, let ep = heroTargetEpisode {
            let withName = (ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep
            return withName.withOriginalTitleFallback(item.originalTitle)
        }
        return item
    }

    var heroDownloadTargetEpisode: EmbyItem? {
        guard item.isSeries, !episodes.isEmpty else { return nil }
        let serverId = effectiveDetailServer?.id
        return DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: episodes,
            preferredFocusId: heroTargetEpisode?.id,
            isDownloadedOrActive: { ep in
                DonbyDownloadManager.shared.isItemDownloadedOrActive(itemId: ep.id, serverId: serverId)
            }
        )
    }

    @ViewBuilder
    private var detailDownloadButton: some View {
        let _ = observedDownloadIndex.revision
        let serverId = effectiveDetailServer?.id
        let nextSeriesEpisode = heroDownloadTargetEpisode
        let singleSeasonAllHandled = item.isSeries && !episodes.isEmpty && nextSeriesEpisode == nil && seasons.count <= 1
        let activeSeriesEntry: DownloadEntry? = singleSeasonAllHandled ? DonbyDownloadManager.shared.entries.first { entry in
            (serverId == nil || entry.serverId == serverId)
                && (entry.status == .downloading || entry.status == .queued)
                && episodes.contains(where: { $0.id == entry.itemId })
        } : nil
        let targetDownloadItem: EmbyItem = {
            if let ep = nextSeriesEpisode {
                let withName = (ep.seriesName == nil || ep.seriesName!.isEmpty) ? ep.withSeriesName(item.name) : ep
                return withName.withOriginalTitleFallback(item.originalTitle)
            }
            return item
        }()
        let matchingEntry: DownloadEntry? = {
            if item.isSeries {
                if let ep = nextSeriesEpisode {
                    return DonbyDownloadManager.shared.entries.first {
                        $0.itemId == ep.id && (serverId == nil || $0.serverId == serverId)
                    }
                }
                if singleSeasonAllHandled {
                    if let active = activeSeriesEntry { return active }
                    return DonbyDownloadManager.shared.entries.first { entry in
                        (serverId == nil || entry.serverId == serverId)
                            && entry.status == .completed
                            && !DonbyDownloadManager.shared.isBackingFileMissing(for: entry)
                            && episodes.contains(where: { $0.id == entry.itemId })
                    }
                }
                return nil
            }
            return DonbyDownloadManager.shared.entries.first { entry in
                entry.itemId == item.id
                    && (serverId == nil || entry.serverId == serverId)
                    && (selectedSourceId.isEmpty || entry.mediaSourceId == selectedSourceId)
                    && !(entry.status == .completed && DonbyDownloadManager.shared.isBackingFileMissing(for: entry))
            }
        }()
        let cachedSummary = (matchingEntry == nil && (!item.isSeries || nextSeriesEpisode != nil)) ? cachedProgressSnapshot(
            forItemId: targetDownloadItem.id,
            serverId: serverId,
            mediaSourceId: targetDownloadItem.id == item.id && !selectedSourceId.isEmpty ? selectedSourceId : nil
        ) : nil
        let serverAllows = effectiveDetailServer.map { appState.canDownload(from: $0) } ?? true
        let defaultInk = Color(red: 0.12, green: 0.12, blue: 0.14)
        let vectorState: DownloadVectorIcon.State = {
            if !serverAllows { return .locked }
            switch matchingEntry?.status {
            case .completed:
                return .completed
            case .downloading, .queued:
                return .active(progress: matchingEntry?.progressFraction ?? 0.08)
            case .paused:
                return .paused
            default:
                return .idle
            }
        }()
        let tintCol: Color = {
            if !serverAllows { return Color(white: 0.50) }
            switch matchingEntry?.status {
            case .completed: return defaultInk
            case .downloading, .queued: return appState.lightSurfaceAccentColor
            case .paused: return appState.lightSurfaceAccentColor
            default: return (cachedSummary != nil) ? appState.lightSurfaceAccentColor : defaultInk
            }
        }()
        let tip: String = {
            if !serverAllows { return L10n.t("detail.hero.text.014", "当前账户套餐不允许下载") }
            switch matchingEntry?.status {
            case .completed: return L10n.t("detail.hero.text.015", "已下载（点击打开下载页面）")
            case .downloading:
                return String(format: L10n.t("detail.hero.text.013", "下载中 %.0f%%"), (matchingEntry?.progressFraction ?? 0) * 100)
            case .queued: return L10n.t("detail.hero.text.016", "已在下载队列等待")
            default:
                if let cached = cachedSummary {
                    return String(format: L10n.t("detail.hero.text.017", "已播放缓存 %.0f%%（点击从断点继续下载至 ~/Movies/Donby）"), cached.progressFraction * 100)
                }
                if let ep = nextSeriesEpisode, let code = ep.episodeCodeString {
                    return "\(L10n.t("detail.episodes.label.012", "下载此集")) · \(code)"
                }
                return item.isSeries ? L10n.t("detail.hero.text.019", "下载首集或未看剧集至 ~/Movies/Donby") : L10n.t("detail.hero.text.018", "下载至 ~/Movies/Donby")
            }
        }()

        LiquidGlassVectorCircleButton(
            size: 38,
            tooltip: tip,
            action: {
                if matchingEntry?.status == .completed || (singleSeasonAllHandled && activeSeriesEntry != nil) {
                    appState.selectSidebarModule(.downloads)
                    return
                }
                guard let server = effectiveDetailServer, !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    appState.showToast(L10n.t("detail.hero.toast.020", "当前为离线模式"), icon: "internaldrive.fill")
                    return
                }
                let downloadTarget = targetDownloadItem
                let preferredSrc = (downloadTarget.id == item.id && !selectedSourceId.isEmpty) ? selectedSourceId : nil
                Task {
                    await appState.enqueueDownload(
                        server: server,
                        item: downloadTarget,
                        seriesItemHint: item.isSeries ? item : nil,
                        preferredSourceId: preferredSrc
                    )
                }
            }
        ) {
            DownloadVectorIcon(state: vectorState, size: 15.5, color: tintCol)
        }
    }

    private var mainPlayButtonTitle: String {
        if item.isSeries, let ep = heroTargetEpisode {
            let code = ep.episodeCodeString ?? ep.name
            if ep.resumePositionSeconds > 0 {
                return L10n.f("detail.hero.text.021", "续播 %1$@ %2$@", "\(code)", "\(ep.resumePositionString)")
            }
            return L10n.f("detail.hero.text.022", "播放 %@", "\(code)")
        }
        if item.resumePositionSeconds > 0 {
            return L10n.f("detail.hero.text.022", "播放 %@", "\(item.resumePositionString)")
        } else if item.isSeries {
            return L10n.t("detail.hero.text.023", "播放第 1 集")
        } else {
            return L10n.t("common.play", "播放")
        }
    }

    private var heroSubtitle: String {
        if item.isEpisode {
            let code = item.episodeCodeString
            let epName = item.name
            if let code, !epName.contains(code) {
                return "\(code) · \(epName)"
            }
            return epName
        } else {
            return item.taglines?.first ?? item.originalTitle ?? item.displaySubtitle
        }
    }

    private var specsSummaryLine: String {
        var parts: [String] = []
        if let runtime = item.runtimeMinutesString { parts.append(runtime) }
        if let date = item.premiereDateString ?? (item.productionYear.map { L10n.f("detail.hero.text.024", "%@年", "\($0)") }) { parts.append(date) }
        if let res = item.resolutionBadge { parts.append(res) }
        if let dyn = item.dynamicRangeTag { parts.append(dyn) }
        if let fps = selectedMediaSource?.mediaStreams?.first(where: { $0.type?.lowercased() == "video" })?.averageFrameRate {
            let cleanFps = Int(fps)
            parts.append("\(cleanFps)FPS")
        }
        if let size = selectedMediaSource?.formattedFileSize { parts.append(size) }
        return parts.joined(separator: " · ")
    }

    private func startPlaybackFromBeginning() {
        let playTarget = heroResolvedPlayTarget
        if playTarget.isEpisode {
            appState.rememberDetailFocusedEpisode(
                seriesKey: detailSeriesKey,
                seasonNumber: playTarget.parentIndexNumber ?? selectedSeasonIndex,
                episodeId: playTarget.id
            )
        }
        let targetServer = effectiveDetailServer
        Task {
            await appState.startPlayback(
                item: playTarget,
                episodesQueue: episodes,
                preferredSourceId: playTarget.id == item.id ? selectedSourceId : nil,
                audioStreamIndex: selectedAudioIndex,
                subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                subtitleExplicitlyOff: didUserDisableSubtitle,
                fromBeginning: true,
                serverOverride: targetServer
            )
        }
    }

    private var streamAndLineSelectorSection: some View {
        let sources = item.mediaSources ?? []
        let currentVersionText = selectedMediaSource?.displayVersionName
            ?? (item.container.map { L10n.f("detail.hero.text.026", "%@ · 原画直连", "\($0.uppercased())") } ?? L10n.t("detail.hero.text.025", "自动选择版本"))
        let currentAudioText = audioStreams.first(where: { $0.index == selectedAudioIndex })?.readableLabel
            ?? audioStreams.first?.readableLabel
            ?? L10n.t("detail.hero.text.027", "默认主音轨")
        let currentSubText: String = {
            if didUserDisableSubtitle { return L10n.t("detail.hero.label.009", "关闭字幕") }
            guard let idx = selectedSubtitleIndex else { return L10n.t("detail.hero.text.028", "自动选择") }
            return subtitleStreams.first(where: { $0.index == idx })?.readableLabel ?? L10n.f("detail.hero.text.029", "字幕轨道 #%@", "\(idx)")
        }()

        return DonbyGlassContainer(spacing: 14) {
        HStack(spacing: 14) {
            LiquidGlassSelectorCard(
                title: L10n.t("detail.hero.title.030", "资源版本"),
                icon: "film.stack.fill",
                valueText: currentVersionText,
                badgeText: appState.preferredVersionPreset.shortTitle,
                accentColor: appState.accentColor,
                badgeForegroundColor: appState.accentTextColor
            ) {
                if sources.isEmpty {
                    Button(L10n.t("detail.hero.action.031", "默认原画版本")) {}
                } else {
                    ForEach(sources) { src in
                        Button {
                            selectedSourceId = src.id
                        } label: {
                            if src.id == selectedMediaSource?.id {
                                Label(src.displayVersionName, systemImage: "checkmark")
                            } else {
                                Text(src.displayVersionName)
                            }
                        }
                    }
                }
                Divider()
                ForEach(PreferredVersionPreset.allCases) { preset in
                    Button {
                        appState.preferredVersionPreset = preset
                        if let matched = sources.preferredSource(for: preset) {
                            selectedSourceId = matched.id
                        }
                        appState.showToast(L10n.f("detail.hero.toast.032", "已切换默认预设：%@", "\(preset.title)"), icon: "slider.horizontal.3")
                    } label: {
                        if appState.preferredVersionPreset == preset {
                            Label(L10n.f("detail.hero.label.033", "默认预设：%@", "\(preset.title)"), systemImage: "checkmark")
                        } else {
                            Text(L10n.f("detail.hero.label.033", "默认预设：%@", "\(preset.title)"))
                        }
                    }
                }
            }

            LiquidGlassSelectorCard(
                title: L10n.t("detail.hero.title.034", "音轨选择"),
                icon: "speaker.wave.2.fill",
                valueText: currentAudioText,
                accentColor: appState.accentColor
            ) {
                if audioStreams.isEmpty {
                    Button(L10n.t("detail.hero.action.035", "自动默认音轨")) {}
                } else {
                    ForEach(audioStreams) { stream in
                        Button {
                            selectedAudioIndex = stream.index
                        } label: {
                            if stream.index == selectedAudioIndex {
                                Label(stream.readableLabel, systemImage: "checkmark")
                            } else {
                                Text(stream.readableLabel)
                            }
                        }
                    }
                }
            }

            LiquidGlassSelectorCard(
                title: L10n.t("detail.hero.title.036", "主字幕"),
                icon: "captions.bubble.fill",
                valueText: currentSubText,
                accentColor: appState.accentColor
            ) {
                Button {
                    didUserDisableSubtitle = true
                    didUserSelectSubtitle = true
                    selectedSubtitleIndex = nil
                    if let srvId = effectiveDetailServer?.id ?? appState.activeServer?.id {
                        appState.recordPrimarySubtitleChoice(
                            serverId: srvId,
                            item: item,
                            preference: .disabled,
                            updateGlobal: false
                        )
                    }
                } label: {
                    if didUserDisableSubtitle {
                        Label(L10n.t("detail.hero.label.009", "关闭字幕"), systemImage: "checkmark")
                    } else {
                        Text(L10n.t("detail.hero.label.009", "关闭字幕"))
                    }
                }
                if !subtitleStreams.isEmpty {
                    Divider()
                    ForEach(subtitleStreams) { stream in
                        Button {
                            didUserDisableSubtitle = false
                            didUserSelectSubtitle = true
                            selectedSubtitleIndex = stream.index
                            if let srvId = effectiveDetailServer?.id ?? appState.activeServer?.id {
                                appState.recordPrimarySubtitleChoice(
                                    serverId: srvId,
                                    item: item,
                                    preference: SubtitleTrackPreference(
                                        isDisabled: false,
                                        language: stream.language,
                                        titleHint: stream.readableLabel,
                                        codec: stream.codec,
                                        isExternal: stream.isExternal == true,
                                        embyStreamIndex: stream.index
                                    )
                                )
                            }
                        } label: {
                            if stream.index == selectedSubtitleIndex {
                                Label(stream.readableLabel, systemImage: "checkmark")
                            } else {
                                Text(stream.readableLabel)
                            }
                        }
                    }
                }
            }
        }
        }
    }

    func playHighestSpecification() {
        let sources = item.mediaSources ?? []
        let bestSource = sources.max { a, b in
            let aBitrate = a.bitrate ?? 0
            let bBitrate = b.bitrate ?? 0
            let aWidth = a.mediaStreams?.first(where: { $0.type?.lowercased() == "video" })?.width ?? 0
            let bWidth = b.mediaStreams?.first(where: { $0.type?.lowercased() == "video" })?.width ?? 0
            return (aBitrate + aWidth * 10_000) < (bBitrate + bWidth * 10_000)
        }

        let targetServer = effectiveDetailServer
        if let best = bestSource {
            if best.id != selectedSourceId {
                selectedSourceId = best.id
                didUserSelectSubtitle = false
                if !didUserDisableSubtitle {
                    selectedSubtitleIndex = nil
                }
                selectedAudioIndex = nil
                syncStreamsForSelectedSource()
            }
            Task {
                await appState.startPlayback(
                    item: item,
                    episodesQueue: episodes,
                    preferredSourceId: best.id,
                    audioStreamIndex: selectedAudioIndex,
                    subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                    subtitleExplicitlyOff: didUserDisableSubtitle,
                    serverOverride: targetServer
                )
                if appState.activePlayback != nil {
                    appState.showToast(L10n.f("detail.hero.toast.037", "正在播放最高画质：%@", "\(best.displayVersionName)"), icon: "sparkles")
                }
            }
        } else {
            Task {
                await appState.startPlayback(
                    item: item,
                    episodesQueue: episodes,
                    audioStreamIndex: selectedAudioIndex,
                    subtitleStreamIndex: didUserSelectSubtitle ? selectedSubtitleIndex : nil,
                    subtitleExplicitlyOff: didUserDisableSubtitle,
                    serverOverride: targetServer
                )
                if appState.activePlayback != nil {
                    appState.showToast(L10n.t("detail.hero.toast.038", "正在播放最高画质版本"), icon: "sparkles")
                }
            }
        }
    }
}
