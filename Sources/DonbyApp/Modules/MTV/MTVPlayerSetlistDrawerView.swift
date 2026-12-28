#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import SwiftUI
import DonbyCore
import DonbyMTVModule

// MARK: - Dark Cinema Setlist Drawer View

public struct MTVPlayerSetlistDrawerView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject public var controller: MTVPlayerCompanionController
    public let accentTint: Color

    public init(controller: MTVPlayerCompanionController, accentTint: Color) {
        self.controller = controller
        self.accentTint = accentTint
    }

    private var isMonochrome: Bool {
        appState.isMonochromeTheme
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerControlCard
            modeShortcutCard
            trackListSection
        }
    }

    // MARK: - Header & Transport Card

    private var headerControlCard: some View {
        PlayerDrawerGlassCard {
            DonbyPanelSectionHeader(
                L10n.t("mtv.setlist.title", "演出曲目表"),
                systemImage: "music.note.list",
                count: controller.tracks.isEmpty ? nil : controller.tracks.count
            ) {
                if let idx = controller.activeChapterIndex, !controller.tracks.isEmpty {
                    DonbyPanelBadge("\(idx + 1)/\(controller.tracks.count)", style: .monospaced)
                }
            }

            if let active = controller.activeChapter {
                VStack(alignment: .leading, spacing: 3) {
                    Text(active.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if let artist = controller.resolvedArtistName, !artist.isEmpty {
                            Text(artist)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text(MTVPlayerCompanionController.formatTimestamp(active.startSeconds))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .padding(.vertical, 2)
            } else if let item = controller.currentItem {
                Text(item.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                MTVSetlistControlButton(
                    systemImage: "backward.end.fill",
                    label: L10n.t("mtv.setlist.prev", "上一首"),
                    isActive: false,
                    isDisabled: controller.tracks.isEmpty,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    action: { controller.previousChapter() }
                )

                MTVSetlistControlButton(
                    systemImage: "forward.end.fill",
                    label: L10n.t("mtv.setlist.next", "下一首"),
                    isActive: false,
                    isDisabled: controller.tracks.isEmpty,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    action: { controller.nextChapter() }
                )

                MTVSetlistControlButton(
                    systemImage: controller.isSingleChapterLoopEnabled ? "repeat.1" : "repeat",
                    label: L10n.t("mtv.setlist.single_loop", "单曲循环"),
                    isActive: controller.isSingleChapterLoopEnabled,
                    isDisabled: controller.tracks.isEmpty,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    action: { controller.toggleSingleChapterLoop() }
                )
            }
        }
    }

    // MARK: - Listening Mode Shortcuts

    private var modeShortcutCard: some View {
        PlayerDrawerGlassCard {
            HStack(spacing: 8) {
                MTVSetlistModeToggleButton(
                    systemImage: "headphones",
                    title: L10n.t("mtv.setlist.pure_listen", "纯听舞台"),
                    isActive: controller.isPureAudioStageEnabled,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    action: { controller.togglePureAudioStage() }
                )

                MTVSetlistModeToggleButton(
                    systemImage: controller.isMiniFloatingModeEnabled ? "pip.exit" : "pip.enter",
                    title: L10n.t("mtv.setlist.mini_window", "迷你悬浮窗"),
                    isActive: controller.isMiniFloatingModeEnabled,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    action: { controller.toggleMiniFloatingMode() }
                )
            }
        }
    }

    // MARK: - Scrollable Chapter Track List

    @ViewBuilder
    private var trackListSection: some View {
        if controller.tracks.isEmpty {
            PlayerDrawerGlassCard {
                VStack(spacing: 8) {
                    Image(systemName: controller.isAudioOnlyMedia ? "waveform" : "music.note.list")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(controller.isAudioOnlyMedia
                         ? L10n.t("mtv.setlist.empty_audio", "当前音频未包含分曲章节标记")
                         : L10n.t("mtv.setlist.empty_video", "当前影片未检测到内嵌章节曲目"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .multilineTextAlignment(.center)
                    Text(L10n.t("mtv.setlist.empty_hint", "MKV / MP4 / 蓝光演唱会包含章节信息时将自动解析为可跳转曲目表"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.44))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
        } else {
            PlayerDrawerGlassCard {
                DonbyPanelSectionHeader(
                    L10n.t("mtv.setlist.track_list", "章节曲目"),
                    systemImage: "list.number"
                ) {
                    if !controller.favoritedChapterIds.isEmpty {
                        DonbyPanelBadge(
                            L10n.f("mtv.setlist.fav_count", "已收藏 %d", controller.favoritedChapterIds.count),
                            style: .subtle
                        )
                    }
                }

                ScrollViewReader { proxy in
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(controller.tracks.enumerated()), id: \.element.id) { idx, track in
                            MTVSetlistTrackRow(
                                index: idx,
                                track: track,
                                isActive: controller.activeChapterIndex == idx,
                                isPlaying: controller.isCurrentlyPlaying,
                                isLoopingThisTrack: controller.isSingleChapterLoopEnabled && controller.activeChapterIndex == idx,
                                isFavorited: controller.favoritedChapterIds.contains(track.id),
                                isMonochrome: isMonochrome,
                                accentTint: accentTint,
                                onSelect: { controller.jumpToChapter(at: idx) },
                                onToggleFavorite: { controller.bookmarkChapterSlice(track) }
                            )
                            .id(track.id)
                        }
                    }
                    .onAppear {
                        if let active = controller.activeChapter {
                            proxy.scrollTo(active.id, anchor: .center)
                        }
                    }
                    .onChange(of: controller.activeChapterIndex) { newIdx in
                        if let newIdx, controller.tracks.indices.contains(newIdx) {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(controller.tracks[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Setlist Row & Controls

private struct MTVSetlistTrackRow: View {
    let index: Int
    let track: MTVChapterTrack
    let isActive: Bool
    let isPlaying: Bool
    let isLoopingThisTrack: Bool
    let isFavorited: Bool
    let isMonochrome: Bool
    let accentTint: Color
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 9) {
                    indexBadge

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 5) {
                            Text(track.title)
                                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                                .foregroundStyle(isActive ? .white : .white.opacity(isHovered ? 0.96 : 0.84))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if isLoopingThisTrack {
                                Image(systemName: "repeat.1")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(isMonochrome ? .white.opacity(0.86) : accentTint)
                            }
                        }

                        HStack(spacing: 6) {
                            Text(MTVPlayerCompanionController.formatTimestamp(track.startSeconds))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(isActive ? 0.72 : 0.48))

                            if let dur = track.durationSeconds, dur >= 1 {
                                Text("·")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.35))
                                Text(MTVPlayerCompanionController.formatTimestamp(dur))
                                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                                    .foregroundStyle(.white.opacity(isActive ? 0.62 : 0.42))
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorited ? "heart.fill" : "heart")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isFavorited
                        ? (isMonochrome ? .white : accentTint)
                        : .white.opacity(isHovered ? 0.78 : 0.40))
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(isFavorited ? Color.white.opacity(0.12) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isFavorited
                  ? L10n.t("mtv.setlist.unfavorite_slice", "取消收藏该曲目切片")
                  : L10n.t("mtv.setlist.favorite_slice", "收藏该曲目切片"))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            PlayerDrawerRowBackground(
                isSelected: isActive,
                isMonochromeTheme: isMonochrome,
                accentColor: accentTint
            )
            .overlay(
                RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous)
                    .fill(isHovered && !isActive ? DonbyPanelTokens.rowHoverFill : .clear)
            )
        )
        .onHover { isHovered = $0 }
    }

    private var indexBadge: some View {
        let activeFill = DonbyPanelTokens.activePillFill(accentTint: accentTint, isMonochrome: isMonochrome)
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)

        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActive ? activeFill : Color.white.opacity(0.08))
            if isActive {
                Image(systemName: isPlaying ? "waveform" : "pause.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(activeFg)
            } else {
                Text(String(format: "%02d", index + 1))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .frame(width: 28, height: 26)
    }
}

private struct MTVSetlistControlButton: View {
    let systemImage: String
    let label: String
    let isActive: Bool
    let isDisabled: Bool
    let accentTint: Color
    let isMonochrome: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let activeBg = DonbyPanelTokens.activePillFill(accentTint: accentTint, isMonochrome: isMonochrome)
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)

        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(isActive ? activeFg : .white.opacity(isDisabled ? 0.32 : (isHovered ? 0.96 : 0.82)))
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 6)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(isActive
                        ? activeBg
                        : Color.white.opacity(isDisabled ? 0.04 : (isHovered ? 0.14 : 0.08)))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

private struct MTVSetlistModeToggleButton: View {
    let systemImage: String
    let title: String
    let isActive: Bool
    let accentTint: Color
    let isMonochrome: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let activeBg = DonbyPanelTokens.activePillFill(accentTint: accentTint, isMonochrome: isMonochrome)
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? activeFg : .white.opacity(isHovered ? 0.96 : 0.80))
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(isActive ? activeBg : Color.white.opacity(isHovered ? 0.14 : 0.075))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Top Bar, Context Menu & Stage Host Views

struct MTVPlayerTopBarControlsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: MTVPlayerCompanionController
    @Binding var activeDrawer: PlayerDrawerTab?

    var body: some View {
        if controller.showsSetlistDrawerTab || controller.isPureAudioStageEnabled || controller.isMiniFloatingModeEnabled {
            HStack(spacing: 6) {
                MTVTopBarPillButton(
                    systemImage: "music.note.list",
                    title: setlistPillTitle,
                    isActive: activeDrawer == .setlist,
                    accentTint: appState.isMonochromeTheme ? .white : appState.accentColor,
                    helpText: L10n.t("mtv.player.topbar.setlist_help", "打开或收起曲目表抽屉"),
                    action: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activeDrawer = (activeDrawer == .setlist) ? nil : .setlist
                        }
                    }
                )

                MTVTopBarPillButton(
                    systemImage: "headphones",
                    title: L10n.t("mtv.player.topbar.pure_listen", "纯听"),
                    isActive: controller.isPureAudioStageEnabled,
                    accentTint: appState.isMonochromeTheme ? .white : appState.accentColor,
                    helpText: L10n.t("mtv.player.topbar.pure_listen_help", "切换省电纯听封面舞台模式"),
                    action: { controller.togglePureAudioStage() }
                )

                MTVTopBarPillButton(
                    systemImage: controller.isMiniFloatingModeEnabled ? "pip.exit" : "pip.enter",
                    title: L10n.t("mtv.player.topbar.mini_window", "迷你窗"),
                    isActive: controller.isMiniFloatingModeEnabled,
                    accentTint: appState.isMonochromeTheme ? .white : appState.accentColor,
                    helpText: L10n.t("mtv.player.topbar.mini_window_help", "切换迷你悬浮听歌窗口"),
                    action: { controller.toggleMiniFloatingMode() }
                )
            }
        }
    }

    private var setlistPillTitle: String {
        if !controller.tracks.isEmpty, let idx = controller.activeChapterIndex {
            return "\(idx + 1)/\(controller.tracks.count)"
        }
        return L10n.t("mtv.player.topbar.setlist", "曲目表")
    }
}

private struct MTVTopBarPillButton: View {
    let systemImage: String
    let title: String
    let isActive: Bool
    let accentTint: Color
    let helpText: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isMonochrome = (accentTint == .white)
        let activeForeground: Color = isMonochrome ? DonbyPanelTokens.activeInkOnLight : .white
        let activeFill: Color = isMonochrome
            ? Color.white.opacity(isHovered ? 0.96 : 0.88)
            : accentTint.opacity(isHovered ? 0.92 : 0.82)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? activeForeground : .white.opacity(isHovered ? 0.96 : 0.80))
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(isActive
                        ? activeFill
                        : Color(red: 0.06, green: 0.065, blue: 0.08).opacity(isHovered ? 0.86 : 0.72))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(isActive ? 0.36 : (isHovered ? 0.28 : 0.18)), lineWidth: 0.7)
                    )
            )
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.14), value: isHovered)
            .animation(.easeOut(duration: 0.16), value: isActive)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

struct MTVPlayerContextMenuItemsView: View {
    @ObservedObject var controller: MTVPlayerCompanionController
    @Binding var activeDrawer: PlayerDrawerTab?

    var body: some View {
        if controller.showsSetlistDrawerTab {
            Button(L10n.t("mtv.player.menu.open_setlist", "打开曲目表")) {
                withAnimation(.easeInOut(duration: 0.18)) { activeDrawer = .setlist }
            }
            if !controller.tracks.isEmpty {
                Button(controller.isSingleChapterLoopEnabled
                    ? L10n.t("mtv.player.menu.single_loop_off", "关闭单曲循环")
                    : L10n.t("mtv.player.menu.single_loop_on", "单曲循环当前章节")) {
                    controller.toggleSingleChapterLoop()
                }
            }
            Button(controller.isPureAudioStageEnabled
                ? L10n.t("mtv.player.menu.pure_listen_off", "退出纯听模式")
                : L10n.t("mtv.player.menu.pure_listen_on", "切换纯听封面模式")) {
                controller.togglePureAudioStage()
            }
            Button(controller.isMiniFloatingModeEnabled
                ? L10n.t("mtv.player.menu.mini_off", "返回完整播放器")
                : L10n.t("mtv.player.menu.mini_on", "打开迷你悬浮窗")) {
                controller.toggleMiniFloatingMode()
            }
        }
    }
}

struct MTVPlayerAudioStageHostView: View {
    @ObservedObject var controller: MTVPlayerCompanionController

    var body: some View {
        if controller.isPureAudioStageEnabled {
            MTVPlayerPureAudioStageView(controller: controller)
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
        }
    }
}
#endif
