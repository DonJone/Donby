#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import SwiftUI
import AppKit
import DonbyCore
import DonbyMTVModule

// MARK: - Pure-Audio Cover Stage Overlay

public struct MTVPlayerPureAudioStageView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject public var controller: MTVPlayerCompanionController
    @ObservedObject private var clock: MTVCompanionClockStore

    public init(controller: MTVPlayerCompanionController) {
        self.controller = controller
        self._clock = ObservedObject(wrappedValue: controller.clock)
    }

    private var isMonochrome: Bool {
        appState.isMonochromeTheme
    }

    private var accentTint: Color {
        isMonochrome ? .white : appState.accentColor
    }

    private var primaryTitle: String {
        if let chapter = controller.activeChapter {
            return chapter.title
        }
        return controller.currentItem?.name ?? L10n.t("mtv.stage.now_playing", "正在播放")
    }

    private var secondarySubtitle: String? {
        var parts: [String] = []
        if let artist = controller.resolvedArtistName, !artist.isEmpty {
            parts.append(artist)
        }
        if controller.activeChapter != nil,
           let concert = controller.currentItem?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !concert.isEmpty,
           !parts.contains(concert) {
            parts.append(concert)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var body: some View {
        ZStack {
            // Deep monochrome dark cinema backdrop with subtle ambient artwork glow
            DonbyGlassPalette.canvasDark
                .ignoresSafeArea()

            if let item = controller.currentItem {
                MediaArtworkView(
                    server: controller.server,
                    item: item,
                    kind: .primary,
                    maxWidth: 480
                )
                .aspectRatio(contentMode: .fill)
                .blur(radius: 56)
                .opacity(0.26)
                .scaleEffect(1.16)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            LinearGradient(
                colors: [
                    Color.black.opacity(0.68),
                    DonbyGlassPalette.frostedDarkTint.opacity(0.84),
                    Color.black.opacity(0.82)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            RadialGradient(
                colors: [accentTint.opacity(0.11), .clear],
                center: .center,
                startRadius: 24,
                endRadius: 380
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            stageCard
                .padding(.horizontal, 28)
                .padding(.vertical, 72)
        }
        .preferredColorScheme(.dark)
    }

    private var stageCard: some View {
        VStack(spacing: 20) {
            // Status & power-saving badges
            HStack(spacing: 8) {
                DonbyPanelBadge(
                    controller.isAudioOnlyMedia
                        ? L10n.t("mtv.stage.badge.audio_only", "纯音频舞台")
                        : L10n.t("mtv.stage.badge.power_saving", "省电纯听模式"),
                    style: .accent(accentTint)
                )

                if let spec = controller.resolvedAudioSpecBadge {
                    DonbyPanelBadge(spec, style: .monospaced)
                }

                if let idx = controller.activeChapterIndex, !controller.tracks.isEmpty {
                    DonbyPanelBadge("\(idx + 1)/\(controller.tracks.count)", style: .monospaced)
                }
            }

            // Album / concert cover artwork frame
            artworkFrame

            // Track & artist typography
            VStack(spacing: 6) {
                Text(primaryTitle)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let secondarySubtitle {
                    Text(secondarySubtitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: 420)

            // Subtle chapter / track progress readout
            if clock.durationSeconds > 1 {
                stageProgressBar
                    .frame(maxWidth: 360)
            }

            // Primary transport & chapter controls
            HStack(spacing: 12) {
                if !controller.tracks.isEmpty {
                    MTVStageCircleButton(
                        systemImage: "backward.end.fill",
                        size: 38,
                        isHighlighted: false,
                        accentTint: accentTint,
                        isMonochrome: isMonochrome,
                        helpText: L10n.t("mtv.setlist.prev", "上一首"),
                        action: { controller.previousChapter() }
                    )
                }

                MTVStageCircleButton(
                    systemImage: controller.isCurrentlyPlaying ? "pause.fill" : "play.fill",
                    size: 48,
                    isHighlighted: true,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    helpText: controller.isCurrentlyPlaying
                        ? L10n.t("player.control.pause", "暂停")
                        : L10n.t("player.control.play", "播放"),
                    action: { controller.togglePlayPause() }
                )

                if !controller.tracks.isEmpty {
                    MTVStageCircleButton(
                        systemImage: "forward.end.fill",
                        size: 38,
                        isHighlighted: false,
                        accentTint: accentTint,
                        isMonochrome: isMonochrome,
                        helpText: L10n.t("mtv.setlist.next", "下一首"),
                        action: { controller.nextChapter() }
                    )

                    MTVStageCircleButton(
                        systemImage: controller.isSingleChapterLoopEnabled ? "repeat.1" : "repeat",
                        size: 36,
                        isHighlighted: controller.isSingleChapterLoopEnabled,
                        accentTint: accentTint,
                        isMonochrome: isMonochrome,
                        helpText: L10n.t("mtv.setlist.single_loop", "单曲循环"),
                        action: { controller.toggleSingleChapterLoop() }
                    )
                }
            }

            // Secondary stage action pills
            HStack(spacing: 10) {
                MTVStageActionPill(
                    systemImage: "pip.enter",
                    title: L10n.t("mtv.stage.open_mini", "迷你悬浮窗"),
                    action: { controller.toggleMiniFloatingMode() }
                )

                if !controller.isAudioOnlyMedia {
                    MTVStageActionPill(
                        systemImage: "play.rectangle",
                        title: L10n.t("mtv.stage.return_video", "返回视频画面"),
                        action: { controller.togglePureAudioStage() }
                    )
                }
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 26)
        .frame(maxWidth: 480)
        .background(
            ZStack {
                PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .withinWindow)
                DonbyPanelTokens.backdropTintColor.opacity(0.62)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(DonbyPanelTokens.surfaceBorder, lineWidth: 0.85)
        )
        .shadow(color: Color.black.opacity(0.54), radius: 32, y: 14)
    }

    private var artworkFrame: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.06))

            if let item = controller.currentItem {
                MediaArtworkView(
                    server: controller.server,
                    item: item,
                    kind: .primary,
                    maxWidth: 520
                )
                .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(.white.opacity(0.42))
            }
        }
        .frame(width: 212, height: 212)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 22, y: 10)
    }

    private var stageProgressBar: some View {
        let range = activeProgressRange
        let ratio = range.total > 0 ? min(max((clock.elapsedSeconds - range.start) / range.total, 0), 1) : 0
        return VStack(spacing: 5) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(accentTint)
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 3.5)

            HStack {
                Text(MTVPlayerCompanionController.formatTimestamp(max(0, clock.elapsedSeconds - range.start)))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.58))
                Spacer()
                Text(MTVPlayerCompanionController.formatTimestamp(range.total))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.58))
            }
        }
    }

    private var activeProgressRange: (start: Double, total: Double) {
        if let chapter = controller.activeChapter,
           let end = chapter.endSeconds,
           end > chapter.startSeconds + 1 {
            return (chapter.startSeconds, end - chapter.startSeconds)
        }
        return (0, max(1, clock.durationSeconds))
    }
}

// MARK: - Mini Floating Player NSPanel Controller

@MainActor
public final class MTVMiniFloatingPlayerController: NSObject, NSWindowDelegate {
    private weak var controller: MTVPlayerCompanionController?
    private var panel: NSPanel?
    private var isClosingProgrammatically: Bool = false

    public init(controller: MTVPlayerCompanionController) {
        self.controller = controller
        super.init()
    }

    public func present(appState: AppState?) {
        guard let controller else { return }
        if let existing = panel {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let size = NSSize(width: 368, height: 112)
        let origin = defaultOrigin(for: size)
        let rect = NSRect(origin: origin, size: size)

        let p = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.appearance = NSAppearance(named: .darkAqua)
        p.delegate = self

        let contentView: AnyView
        if let appState {
            contentView = AnyView(
                MTVMiniFloatingPlayerContentView(controller: controller)
                    .environmentObject(appState)
                    .preferredColorScheme(.dark)
            )
        } else {
            contentView = AnyView(
                MTVMiniFloatingPlayerContentView(controller: controller)
                    .preferredColorScheme(.dark)
            )
        }

        let hostingView = NSHostingView(rootView: contentView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = hostingView

        self.panel = p
        p.orderFrontRegardless()
    }

    public func close() {
        guard let p = panel else { return }
        isClosingProgrammatically = true
        p.delegate = nil
        p.orderOut(nil)
        p.close()
        isClosingProgrammatically = false
        panel = nil
    }

    public func windowWillClose(_ notification: Notification) {
        panel = nil
        if !isClosingProgrammatically {
            controller?.exitMiniFloatingMode(restoreMainWindow: true)
        }
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(
            x: visible.maxX - size.width - 24,
            y: visible.minY + 28
        )
    }
}

// MARK: - Mini Floating Window Content View

private struct MTVMiniFloatingPlayerContentView: View {
    @ObservedObject var controller: MTVPlayerCompanionController
    @ObservedObject private var clock: MTVCompanionClockStore

    init(controller: MTVPlayerCompanionController) {
        self.controller = controller
        self._clock = ObservedObject(wrappedValue: controller.clock)
    }

    private var isMonochrome: Bool {
        controller.appState?.isMonochromeTheme ?? true
    }

    private var accentTint: Color {
        isMonochrome ? .white : (controller.appState?.accentColor ?? .white)
    }

    private var trackTitle: String {
        controller.activeChapter?.title
            ?? controller.currentItem?.name
            ?? L10n.t("mtv.stage.now_playing", "正在播放")
    }

    private var subtitleLine: String {
        if let artist = controller.resolvedArtistName, !artist.isEmpty {
            return artist
        }
        if controller.activeChapter != nil, let concert = controller.currentItem?.name, !concert.isEmpty {
            return concert
        }
        return L10n.t("mtv.mini.subtitle_fallback", "Donby 迷你听歌窗")
    }

    private var progressRatio: Double {
        if let chapter = controller.activeChapter,
           let end = chapter.endSeconds,
           end > chapter.startSeconds + 1 {
            return min(max((clock.elapsedSeconds - chapter.startSeconds) / (end - chapter.startSeconds), 0), 1)
        }
        guard clock.durationSeconds > 1 else { return 0 }
        return min(max(clock.elapsedSeconds / clock.durationSeconds, 0), 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                // Compact cover artwork
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                    if let item = controller.currentItem {
                        MediaArtworkView(
                            server: controller.server,
                            item: item,
                            kind: .primary,
                            maxWidth: 160
                        )
                        .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                )

                // Track metadata
                VStack(alignment: .leading, spacing: 3) {
                    Text(trackTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(subtitleLine)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.60))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        if let idx = controller.activeChapterIndex, !controller.tracks.isEmpty {
                            Text("\(idx + 1)/\(controller.tracks.count)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        if controller.isSingleChapterLoopEnabled {
                            Image(systemName: "repeat.1")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(accentTint)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Compact controls (non-draggable)
                HStack(spacing: 5) {
                    if !controller.tracks.isEmpty {
                        MTVMiniIconButton(
                            systemImage: "backward.end.fill",
                            helpText: L10n.t("mtv.setlist.prev", "上一首"),
                            action: { controller.previousChapter() }
                        )
                    }

                    MTVMiniIconButton(
                        systemImage: controller.isCurrentlyPlaying ? "pause.fill" : "play.fill",
                        isPrimary: true,
                        accentTint: accentTint,
                        isMonochrome: isMonochrome,
                        helpText: controller.isCurrentlyPlaying
                            ? L10n.t("player.control.pause", "暂停")
                            : L10n.t("player.control.play", "播放"),
                        action: { controller.togglePlayPause() }
                    )

                    if !controller.tracks.isEmpty {
                        MTVMiniIconButton(
                            systemImage: "forward.end.fill",
                            helpText: L10n.t("mtv.setlist.next", "下一首"),
                            action: { controller.nextChapter() }
                        )
                    }

                    MTVMiniIconButton(
                        systemImage: "arrow.up.left.and.arrow.down.right",
                        helpText: L10n.t("mtv.mini.return_full", "返回完整播放器"),
                        action: { controller.exitMiniFloatingMode(restoreMainWindow: true) }
                    )
                }
                .background(PlayerNonDraggableBackdrop())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)

            // Thin bottom progress accent bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                    Rectangle()
                        .fill(accentTint.opacity(0.85))
                        .frame(width: max(0, geo.size.width * progressRatio))
                }
            }
            .frame(height: 2.5)
        }
        .frame(width: 368, height: 112)
        .background(
            ZStack {
                PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .behindWindow)
                DonbyPanelTokens.backdropTintColor.opacity(0.58)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyPanelTokens.surfaceBorder, lineWidth: 0.85)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Shared Stage & Mini Buttons

private struct MTVStageCircleButton: View {
    let systemImage: String
    let size: CGFloat
    let isHighlighted: Bool
    let accentTint: Color
    let isMonochrome: Bool
    let helpText: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let activeFill = DonbyPanelTokens.activePillFill(accentTint: accentTint, isMonochrome: isMonochrome)
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(isHighlighted ? activeFg : .white.opacity(isHovered ? 1.0 : 0.86))
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(isHighlighted ? activeFill : Color.white.opacity(isHovered ? 0.16 : 0.09))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct MTVStageActionPill: View {
    let systemImage: String
    let title: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.84))
            .padding(.horizontal, 13)
            .padding(.vertical, 7.5)
            .background(
                Capsule()
                    .fill(Color.white.opacity(isHovered ? 0.15 : 0.085))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct MTVMiniIconButton: View {
    let systemImage: String
    var isPrimary: Bool = false
    var accentTint: Color = .white
    var isMonochrome: Bool = true
    let helpText: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let activeFill = DonbyPanelTokens.activePillFill(accentTint: accentTint, isMonochrome: isMonochrome)
        let activeFg = DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: isPrimary ? 12.5 : 11, weight: .semibold))
                .foregroundStyle(isPrimary ? activeFg : .white.opacity(isHovered ? 1.0 : 0.78))
                .frame(width: isPrimary ? 30 : 26, height: isPrimary ? 30 : 26)
                .background(
                    Circle()
                        .fill(isPrimary ? activeFill : Color.white.opacity(isHovered ? 0.15 : 0.07))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}
#endif
