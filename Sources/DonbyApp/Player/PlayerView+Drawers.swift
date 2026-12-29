import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

extension PlayerView {
    private func drawerGlassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        PlayerDrawerGlassCard(content: content)
    }

    private func drawerRowBackground(isSelected: Bool) -> some View {
        PlayerDrawerRowBackground(
            isSelected: isSelected,
            isMonochromeTheme: appState.isMonochromeTheme,
            accentColor: appState.accentColor
        )
    }

    func drawerSelectedAccentTint() -> Color {
        appState.isMonochromeTheme ? .white : appState.accentColor
    }

    func drawerDelayStepButton(_ label: String, action: @escaping () -> Void) -> some View {
        PlayerDrawerDelayStepButton(label: label, action: action)
    }

    func drawerSegmentedPill<T: Hashable & Identifiable>(
        options: [T],
        selection: T,
        title: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        PlayerDrawerSegmentedPill(options: options, selection: selection, title: title, onSelect: onSelect)
    }

    private var availableDrawerTabs: [PlayerDrawerTab] {
        var tabs: [PlayerDrawerTab] = [.playlist]
        if companionBox.companion?.showsSetlistDrawerTab == true {
            tabs.append(.setlist)
        }
        tabs.append(contentsOf: [.tracks, .danmaku, .mediaInfo])
        if companionBox.companion?.showsCompanionDrawerTab == true {
            tabs.append(.watchParty)
        }
        return tabs
    }

    func rightDrawerPanel(tab: PlayerDrawerTab) -> some View {
        DonbyPanelShell(
            title: tab.displayTitle,
            width: 344,
            padding: 18,
            spacing: 14,
            fillsHeight: true
        ) {
            PlayerDrawerCloseButton {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = nil }
            }
        } content: {
            PlayerDrawerPrimaryTabBar(
                tabs: availableDrawerTabs,
                selection: tab,
                isMonochromeTheme: appState.isMonochromeTheme,
                accentColor: appState.accentColor,
                onSelect: { nextTab in
                    syncVisiblePlaybackStateFromBox()
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeDrawer = nextTab
                    }
                }
            )

            ScrollViewReader { scrollProxy in
                ScrollView(showsIndicators: false) {
                    switch tab {
                    case .playlist:
                        let currentIndex = episodesQueue.firstIndex(where: { $0.id == currentItem.id })
                        let playlistSegments = EpisodeSegmenter.segments(for: episodesQueue)
                        let currentSegIdx = EpisodeSegmenter.segmentIndex(
                            containingEpisodeId: currentItem.id,
                            in: episodesQueue,
                            segments: playlistSegments
                        )
                        let activeSegIdx: Int? = {
                            guard !playlistSegments.isEmpty else { return nil }
                            if let selected = selectedPlaylistSegmentIndex, playlistSegments.indices.contains(selected) {
                                return selected
                            }
                            return currentSegIdx ?? 0
                        }()
                        let displayedRange: Range<Int> = {
                            if let idx = activeSegIdx, playlistSegments.indices.contains(idx) {
                                return playlistSegments[idx].range
                            }
                            return 0..<episodesQueue.count
                        }()
                        let displayedEntries: [(Int, EmbyItem)] = displayedRange.map { ($0, episodesQueue[$0]) }

                        VStack(alignment: .leading, spacing: 10) {
                            if episodesQueue.count > 1, let idx = currentIndex {
                                DonbyPanelSectionHeader(
                                    L10n.t("player.drawer.playlist_items", "剧集列表"),
                                    systemImage: "list.bullet"
                                ) {
                                    DonbyPanelBadge("\(idx + 1)/\(episodesQueue.count)", style: .monospaced)
                                }
                            }

                            if !playlistSegments.isEmpty, let activeSegIdx {
                                playlistSegmentStrip(
                                    segments: playlistSegments,
                                    activeIndex: activeSegIdx,
                                    playingIndex: currentSegIdx
                                )
                            }

                            if episodesQueue.isEmpty {
                                Text(L10n.t("player.drawer.playlist_empty", "当前播放队列为空"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.48))
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 20)
                            } else {
                                LazyVStack(alignment: .leading, spacing: 6) {
                                    ForEach(displayedEntries, id: \.1.id) { idx, ep in
                                        let isCurrent = ep.id == currentItem.id
                                        let badgeLabel = ep.episodeCodeString ?? String(format: "%02d", ep.indexNumber ?? (idx + 1))
                                        DonbyPanelOptionRow(
                                            title: ep.name,
                                            subtitle: ep.runtimeMinutesString,
                                            isSelected: isCurrent,
                                            accentTint: drawerSelectedAccentTint(),
                                            isMonochrome: appState.isMonochromeTheme,
                                            action: { switchToEpisode(ep) }
                                        ) {
                                            ZStack {
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(isCurrent
                                                          ? DonbyPanelTokens.activePillFill(accentTint: drawerSelectedAccentTint(), isMonochrome: appState.isMonochromeTheme)
                                                          : Color.white.opacity(0.08))
                                                if isCurrent {
                                                    Image(systemName: "play.fill")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(DonbyPanelTokens.activePillForeground(isMonochrome: appState.isMonochromeTheme))
                                                } else {
                                                    Text(badgeLabel)
                                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                        .foregroundStyle(.white.opacity(0.75))
                                                        .lineLimit(1)
                                                        .minimumScaleFactor(0.75)
                                                        .padding(.horizontal, 3)
                                                }
                                            }
                                            .frame(width: 34, height: 26)
                                        } trailing: {
                                            if episodesQueue.count > 1 && isCurrent {
                                                DonbyPanelBadge(badgeLabel, style: .monospaced)
                                            }
                                        }
                                        .id(ep.id)
                                    }
                                }
                                .onAppear {
                                    DispatchQueue.main.async {
                                        scrollProxy.scrollTo(currentItem.id, anchor: .center)
                                    }
                                }
                                .donbyOnChange(of: currentItem.id) { newId in
                                    if let nextSeg = EpisodeSegmenter.segmentIndex(
                                        containingEpisodeId: newId,
                                        in: episodesQueue,
                                        segments: EpisodeSegmenter.segments(for: episodesQueue)
                                    ) {
                                        selectedPlaylistSegmentIndex = nextSeg
                                    }
                                    DispatchQueue.main.async {
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            scrollProxy.scrollTo(newId, anchor: .center)
                                        }
                                    }
                                }
                                .donbyOnChange(of: activeSegIdx) { newSegIdx in
                                    let segs = EpisodeSegmenter.segments(for: episodesQueue)
                                    guard let newSegIdx, segs.indices.contains(newSegIdx) else { return }
                                    let slice = segs[newSegIdx].slice(from: episodesQueue)
                                    let targetId = slice.contains(where: { $0.id == currentItem.id }) ? currentItem.id : slice.first?.id
                                    if let targetId {
                                        DispatchQueue.main.async {
                                            scrollProxy.scrollTo(targetId, anchor: targetId == currentItem.id ? .center : .top)
                                        }
                                    }
                                }
                            }
                        }

                    case .tracks:
                    let subOptions = cachedSubtitleOptions
                    let subtitleStatus = activeSubtitleStatus(options: subOptions)
                    VStack(alignment: .leading, spacing: 10) {
                        DonbyPanelSegmentedControl(
                            options: TracksDrawerSection.allCases,
                            selection: tracksDrawerSection,
                            title: { $0.displayTitle },
                            onSelect: { tracksDrawerSection = $0 }
                        )

                        PlayerSubtitleStatusCard(
                            status: subtitleStatus,
                            accentTint: drawerSelectedAccentTint()
                        )

                        if tracksDrawerSection == .tracks {
                            let audioOptions = cachedAudioOptions

                            DonbyPanelCard(spacing: 8) {
                                DonbyPanelSectionHeader(
                                    L10n.t("player.tracks.audio", "音频轨道"),
                                    systemImage: "waveform",
                                    count: audioOptions.isEmpty ? nil : audioOptions.count
                                )

                                if audioOptions.isEmpty {
                                    Text(L10n.t("player.tracks.no_audio", "未检测到可用音轨"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.48))
                                        .padding(.vertical, 2)
                                } else {
                                    VStack(spacing: 5) {
                                        ForEach(audioOptions) { option in
                                            let isSel = (activeAudioAVIndex == option.avStreamIndex)
                                            DonbyPanelOptionRow(
                                                title: option.label,
                                                isSelected: isSel,
                                                accentTint: drawerSelectedAccentTint(),
                                                isMonochrome: appState.isMonochromeTheme,
                                                action: { selectAudioOption(option) }
                                            ) {
                                                Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                                    .font(.system(size: 12.5, weight: .semibold))
                                                    .foregroundStyle(isSel ? drawerSelectedAccentTint() : .white.opacity(0.36))
                                            }
                                        }
                                    }
                                }
                            }

                            DonbyPanelCard(spacing: 8) {
                                DonbyPanelSectionHeader(
                                    L10n.t("subtitle.primary.title", "主字幕"),
                                    systemImage: "captions.bubble.fill",
                                    count: subOptions.isEmpty ? nil : subOptions.count
                                ) {
                                    DonbyPanelActionButton(
                                        L10n.t("subtitle.primary.load_local", "加载本地..."),
                                        role: .ghost,
                                        accentTint: drawerSelectedAccentTint(),
                                        isMonochrome: appState.isMonochromeTheme
                                    ) {
                                        promptLocalExternalSubtitleFile(asSecondary: false)
                                    }
                                }

                                VStack(spacing: 5) {
                                    let isOff = (activeSubtitleSelection == .off)
                                    DonbyPanelOptionRow(
                                        title: L10n.t("subtitle.off", "关闭字幕"),
                                        isSelected: isOff,
                                        accentTint: drawerSelectedAccentTint(),
                                        isMonochrome: appState.isMonochromeTheme,
                                        action: { disableSubtitles(showFeedback: true) }
                                    ) {
                                        Image(systemName: isOff ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(isOff ? drawerSelectedAccentTint() : .white.opacity(0.36))
                                    }

                                    ForEach(subOptions) { option in
                                        let isSel = (activeSubtitleSelection == option.selection)
                                        DonbyPanelOptionRow(
                                            title: option.label,
                                            isSelected: isSel,
                                            accentTint: drawerSelectedAccentTint(),
                                            isMonochrome: appState.isMonochromeTheme,
                                            action: { selectSubtitleOption(option) }
                                        ) {
                                            Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(isSel ? drawerSelectedAccentTint() : .white.opacity(0.36))
                                        } trailing: {
                                            if let badge = option.badge, !badge.isEmpty {
                                                DonbyPanelBadge(badge, style: .subtle)
                                            }
                                        }
                                    }
                                }
                            }

                            DonbyPanelCard(spacing: 8) {
                                DonbyPanelSectionHeader(
                                    L10n.t("subtitle.secondary.title", "双语副字幕"),
                                    systemImage: "text.bubble"
                                )

                                DonbyPanelMenuButton(
                                    title: secondarySubtitleStatusTitle(options: subOptions),
                                    systemImage: "captions.bubble",
                                    isHighlighted: activeSecondarySubtitleSelection != .off,
                                    accentTint: drawerSelectedAccentTint(),
                                    isMonochrome: appState.isMonochromeTheme
                                ) {
                                    Button(L10n.t("subtitle.secondary.off", "关闭副字幕")) { disableSecondarySubtitle() }
                                    Divider()
                                    PlayerSubtitleTrackMenuItems(
                                        options: subOptions,
                                        selected: activeSecondarySubtitleSelection,
                                        includeBadge: false,
                                        onSelect: selectSecondarySubtitleOption
                                    )
                                    Divider()
                                    Button(L10n.t("subtitle.secondary.load_local_file", "加载本地副字幕文件...")) { promptLocalExternalSubtitleFile(asSecondary: true) }
                                }
                            }
                        } else {
                            PlayerSubtitleStyleDrawerView(
                                appState: appState,
                                hasActivePrimary: activeSubtitleSelection != .off,
                                hasActiveSecondary: activeSecondarySubtitleSelection != .off,
                                hasPlayerHandle: playerHandle != nil,
                                isAutoAligningSubtitle: isAutoAligningSubtitle,
                                lastAutoAlignSummary: lastAutoAlignSummary,
                                lastSubtitleAlignUndo: lastSubtitleAlignUndo,
                                secondarySubtitleTimeScale: secondarySubtitleTimeScale,
                                isSecondaryAlignedToPrimary: isSecondaryAlignedToPrimary,
                                accentTint: drawerSelectedAccentTint(),
                                onAutoAlignAudio: { runAutoAlignAudioToSubtitle() },
                                onAutoAlignDual: { runAutoAlignDualSubtitles() },
                                onUndoAlign: { undoLastSubtitleAlignment() },
                                onResetScale: { resetSecondarySubtitleTimeScale() },
                                onLivePreviewStyle: { preview in
                                    applyKernelSubtitleStyle(styleOverride: preview)
                                },
                                drawerDelayStepButton: { label, action in
                                    AnyView(drawerDelayStepButton(label, action: action))
                                }
                            )
                        }
                    }

                case .mediaInfo:
                    PlayerMediaInfoDrawerContentView(
                        telemetry: telemetry,
                        colorPipelineState: colorPipelineState,
                        superFrameSummary: superFrameSummaryText,
                        superResolutionSummary: superResolutionSummaryText,
                        isLocalOrOfflineMedia: currentResource.isLocalOrOfflineMedia,
                        isTurboActive: activeTurboHandle != nil,
                        connectionBudget: appState.effectiveConnectionBudget(for: session.server),
                        activeLineName: session.server.activeLineName,
                        onExportDiagnostics: { exportRedactedDiagnostics() },
                        onShowLogs: { showLogSheet = true }
                    )

                case .danmaku:
                    DanmakuPlayerDrawerView(
                        controller: danmakuController,
                        server: resolvedServer,
                        currentItem: currentItem,
                        currentMediaSource: currentResource.mediaSource,
                        accentTint: drawerSelectedAccentTint()
                    )

                case .setlist:
                    if let companion = companionBox.companion {
                        companion.makeSetlistDrawerContent(accentTint: drawerSelectedAccentTint())
                    }

                case .watchParty:
                    watchPartyDrawerContent
                    }
                }
            }
        }
        .shadow(color: Color.black.opacity(0.42), radius: 22, x: -4, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.surfaceRadius, style: .continuous))
        .onTapGesture {}
        .padding(.top, showControls ? 68 : 14)
        .padding(.bottom, (showControls && bottomControlBarHeight > 0) ? (bottomControlBarHeight + 8) : 14)
        .padding(.trailing, 14)
    }

    @ViewBuilder
    private func playlistSegmentStrip(
        segments: [EpisodeSegment],
        activeIndex: Int,
        playingIndex: Int?
    ) -> some View {
        let activeFill = DonbyPanelTokens.activePillFill(
            accentTint: drawerSelectedAccentTint(),
            isMonochrome: appState.isMonochromeTheme
        )
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: appState.isMonochromeTheme)

        ScrollViewReader { segProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(segments) { seg in
                        let isActive = seg.id == activeIndex
                        let containsPlaying = (playingIndex == seg.id) && !isActive
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedPlaylistSegmentIndex = seg.id
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if containsPlaying {
                                    Circle()
                                        .fill(Color.white.opacity(0.85))
                                        .frame(width: 4, height: 4)
                                }
                                Text(seg.label)
                                    .font(.system(size: 11, weight: isActive ? .semibold : .medium, design: .monospaced))
                                    .foregroundStyle(isActive ? activeFg : Color.white.opacity(0.72))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(isActive ? activeFill : Color.white.opacity(0.08))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(seg.id)
                    }
                }
                .padding(.vertical, 1)
            }
            .onAppear {
                DispatchQueue.main.async {
                    segProxy.scrollTo(activeIndex, anchor: .center)
                }
            }
            .donbyOnChange(of: activeIndex) { newIdx in
                withAnimation(.easeInOut(duration: 0.18)) {
                    segProxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }

    func osdInfoRow(_ key: String, _ val: String) -> some View {
        HStack {
            Text(key).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(val).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(.white).lineLimit(1)
        }
        .padding(.vertical, 3)
    }
}

private struct PlayerMediaInfoDrawerContentView: View {
    @ObservedObject var telemetry: PlayerHUDTelemetry
    let colorPipelineState: PlayerColorPipelineState
    let superFrameSummary: String
    let superResolutionSummary: String
    let isLocalOrOfflineMedia: Bool
    let isTurboActive: Bool
    let connectionBudget: Int
    let activeLineName: String
    let onExportDiagnostics: () -> Void
    let onShowLogs: () -> Void

    var body: some View {
        let stats = telemetry.kernelStats
        VStack(alignment: .leading, spacing: 12) {
            DonbyPanelCard(spacing: 6) {
                mediaInfoRow(L10n.t("player.media_info.decode_mode", "解码方式"), stats.is_hw_accelerated ? L10n.t("player.decoder.hardware", "硬件解码") : L10n.t("player.decoder.software", "软件解码"))
                mediaInfoRow(L10n.t("player.media_info.dynamic_range", "动态范围"), stats.is_dolby_vision ? "Dolby Vision" : (stats.is_hdr ? "HDR10" : "SDR"))
                mediaInfoRow(L10n.t("player.media_info.color_management", "色彩管理"), colorPipelineState.drawerSummary, allowWrap: true)
                mediaInfoRow(L10n.t("player.superFrame.title", "超帧"), superFrameSummary)
                mediaInfoRow(L10n.t("player.superResolution.title", "超分"), superResolutionSummary)
                if !isLocalOrOfflineMedia {
                    mediaInfoRow(L10n.t("player.media_info.current_rate", "当前速率"), String(format: "%.1f MB/s", max(0.0, telemetry.displayDownloadSpeedMBs)))
                }
                mediaInfoRow(L10n.t("player.media_info.buffered_ahead", "缓冲时长"), L10n.f("player.media_info.buffered_ahead_value", "+%.1f 秒", telemetry.bufferedAheadSeconds))
                mediaInfoRow(L10n.t("player.media_info.read_ahead_cache", "预读缓存"), "\(stats.cached_bytes / 1024 / 1024) MB")
                mediaInfoRow(
                    L10n.t("player.media_info.load_mode", "加载方式"),
                    isLocalOrOfflineMedia
                        ? L10n.t("player.media_info.load_mode.local_offline", "本地离线文件")
                        : (isTurboActive ? L10n.f("player.media_info.load_mode.multithread", "多线程并发 (%lld 线程)", Int(connectionBudget)) : L10n.t("player.media_info.load_mode.sequential", "顺序读取"))
                )
                mediaInfoRow(L10n.t("player.media_info.resolution", "分辨率"), "\(stats.width) × \(stats.height)")
                mediaInfoRow(L10n.t("player.media_info.frame_rate", "帧率"), String(format: "%.3f fps", stats.fps))
                mediaInfoRow(L10n.t("player.media_info.video_codec", "视频编码"), PlayerView.cString(from: stats.video_codec))
                mediaInfoRow(L10n.t("player.media_info.audio_codec", "音频编码"), PlayerView.cString(from: stats.audio_codec))
                mediaInfoRow(L10n.t("player.media_info.playback_line", "播放线路"), activeLineName)
            }

            DonbyPanelCard(spacing: 4, padding: 6) {
                DonbyPanelOptionRow(
                    title: L10n.t("player.media_info.copy_diagnostics", "复制脱敏诊断报告"),
                    isSelected: false,
                    action: onExportDiagnostics
                ) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 20)
                } trailing: {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                }

                DonbyPanelOptionRow(
                    title: L10n.t("player.media_info.view_logs", "查看运行日志 (快捷键 L)"),
                    isSelected: false,
                    action: onShowLogs
                ) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 20)
                } trailing: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
        }
    }

    private func mediaInfoRow(_ title: String, _ value: String, allowWrap: Bool = false) -> some View {
        HStack(alignment: allowWrap ? .firstTextBaseline : .center) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
            Spacer(minLength: 10)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(allowWrap ? 2 : 1)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: allowWrap)
                .help(value)
        }
        .padding(.vertical, 3)
    }
}

struct PlayerDrawerCloseButton: View {
    let action: () -> Void

    var body: some View {
        DonbyPanelIconButton(
            systemImage: "xmark",
            help: L10n.t("player.drawer.close_panel", "关闭面板"),
            action: action
        )
    }
}

private struct PlayerDrawerDelayStepButton: View {
    let label: String
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.88))
                .frame(minWidth: 36, minHeight: 24)
                .padding(.horizontal, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(isHovered ? 0.16 : 0.085))
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct PlayerDrawerPrimaryTabBar: View {
    let tabs: [PlayerDrawerTab]
    let selection: PlayerDrawerTab
    let isMonochromeTheme: Bool
    let accentColor: Color
    let onSelect: (PlayerDrawerTab) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(tabs) { tab in
                PlayerDrawerPrimaryTabItem(
                    tab: tab,
                    isSelected: tab == selection,
                    isMonochromeTheme: isMonochromeTheme,
                    accentColor: accentColor,
                    onSelect: { onSelect(tab) }
                )
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: DonbyPanelTokens.controlRadius, style: .continuous)
                .fill(DonbyPanelTokens.controlTrackFill)
        )
    }
}

private struct PlayerDrawerPrimaryTabItem: View {
    let tab: PlayerDrawerTab
    let isSelected: Bool
    let isMonochromeTheme: Bool
    let accentColor: Color
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochromeTheme)
        let activeBg = DonbyPanelTokens.activePillFill(accentTint: accentColor, isMonochrome: isMonochromeTheme)
        let iconColor: Color = {
            if isSelected { return activeFg }
            return isHovered ? .white.opacity(0.92) : .white.opacity(0.58)
        }()
        let labelColor: Color = {
            if isSelected { return activeFg }
            return isHovered ? .white.opacity(0.92) : .white.opacity(0.58)
        }()
        let fillColor: Color = {
            if isSelected { return activeBg }
            return isHovered ? Color.white.opacity(0.06) : .clear
        }()

        Button(action: onSelect) {
            VStack(spacing: 3) {
                Image(systemName: isSelected ? tab.activeSystemImage : tab.systemImage)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconColor)
                    .frame(height: 14)

                Text(tab.shortTitle)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: DonbyPanelTokens.controlThumbRadius, style: .continuous).fill(fillColor))
            .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.controlThumbRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tab.displayTitle)
        .onHover { isHovered = $0 }
    }
}

struct PlayerDrawerSegmentedPill<T: Hashable & Identifiable>: View {
    let options: [T]
    let selection: T
    let title: (T) -> String
    let onSelect: (T) -> Void

    var body: some View {
        DonbyPanelSegmentedControl(
            options: options,
            selection: selection,
            title: title,
            onSelect: onSelect
        )
    }
}

struct PlayerSubtitleStatusCard: View {
    let status: ActiveSubtitleStatus
    let accentTint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: status.isActive ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(status.isActive ? accentTint : .white.opacity(0.48))

                switch status {
                case .off:
                    Text(L10n.t("subtitle.status.none", "当前未开启字幕"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.56))
                        .lineLimit(1)
                case .single(let track), .singleBilingual(let track):
                    Text(track.label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(track.displayTitle)
                case .secondaryOnly(let track):
                    Text(track.label)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(track.displayTitle)
                case .dualSynthesized(let primary, _, _, _):
                    Text(primary.label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(primary.displayTitle)
                }

                Spacer(minLength: 6)

                DonbyPanelBadge(
                    status.modeBadgeText,
                    style: status.isActive ? .accent(accentTint) : .subtle
                )
            }

            if case .dualSynthesized(_, let secondary, _, _) = status {
                HStack(spacing: 6) {
                    Text(L10n.t("subtitle.role.secondary", "副"))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white.opacity(0.10)))
                    Text(secondary.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(secondary.displayTitle)
                    Spacer(minLength: 4)
                    if let badge = secondary.badge, !badge.isEmpty {
                        DonbyPanelBadge(badge, style: .subtle)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DonbyPanelTokens.cardRadius, style: .continuous)
                .fill(DonbyPanelTokens.cardFill)
        )
    }
}
