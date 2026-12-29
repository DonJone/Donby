import SwiftUI
import Foundation
import AppKit
import DonbyCore
import DonbyKernelC

public enum PlayerDrawerTab: String, CaseIterable, Identifiable {
    case playlist = "播放列表"
    case setlist = "曲目表"
    case tracks = "音轨与字幕"
    case danmaku = "弹幕"
    case mediaInfo = "流媒体信息"
    case watchParty = "同看房间"
    public var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .playlist: return L10n.t("player.drawer.tab.playlist", "播放列表")
        case .setlist: return L10n.t("player.drawer.tab.setlist", "曲目表")
        case .tracks: return L10n.t("player.drawer.tab.tracks", "音轨与字幕")
        case .danmaku: return L10n.t("player.drawer.tab.danmaku", "弹幕")
        case .mediaInfo: return L10n.t("player.drawer.tab.media_info", "流媒体信息")
        case .watchParty: return L10n.t("player.drawer.tab.watch_party", "同看房间")
        }
    }

    var shortTitle: String {
        switch self {
        case .playlist: return L10n.t("player.drawer.tab.playlist.short", "列表")
        case .setlist: return L10n.t("player.drawer.tab.setlist.short", "曲目")
        case .tracks: return L10n.t("player.drawer.tab.tracks.short", "轨道")
        case .danmaku: return L10n.t("player.drawer.tab.danmaku.short", "弹幕")
        case .mediaInfo: return L10n.t("player.drawer.tab.media_info.short", "信息")
        case .watchParty: return L10n.t("player.drawer.tab.watch_party.short", "同看")
        }
    }

    var systemImage: String {
        switch self {
        case .playlist: return "list.bullet"
        case .setlist: return "music.note.list"
        case .tracks: return "slider.horizontal.3"
        case .danmaku: return "text.bubble"
        case .mediaInfo: return "info.circle"
        case .watchParty: return "person.2"
        }
    }

    var activeSystemImage: String {
        switch self {
        case .playlist: return "list.bullet"
        case .setlist: return "music.note.list"
        case .tracks: return "slider.horizontal.3"
        case .danmaku: return "text.bubble.fill"
        case .mediaInfo: return "info.circle.fill"
        case .watchParty: return "person.2.fill"
        }
    }
}

enum PlayerSubtitleSelection: Equatable {
    case off
    case embedded(avStreamIndex: Int)
    case remoteExternal(url: URL)
    case localExternal(url: URL)
}

struct PlayerAudioTrackOption: Identifiable, Equatable {
    var id: String { "audio-\(avStreamIndex)" }
    let avStreamIndex: Int
    let embyIndex: Int?
    let label: String
}

struct PlayerSubtitleTrackOption: Identifiable, Equatable {
    let id: String
    let selection: PlayerSubtitleSelection
    let embyIndex: Int?
    let label: String
    let badge: String?
    let externalItem: SubtitleResourceItem?
    let language: String?
    let codec: String?
    let isDefault: Bool

    init(
        id: String,
        selection: PlayerSubtitleSelection,
        embyIndex: Int?,
        label: String,
        badge: String?,
        externalItem: SubtitleResourceItem?,
        language: String? = nil,
        codec: String? = nil,
        isDefault: Bool = false
    ) {
        self.id = id
        self.selection = selection
        self.embyIndex = embyIndex
        self.label = label
        self.badge = badge
        self.externalItem = externalItem
        self.language = language
        self.codec = codec
        self.isDefault = isDefault
    }

    var trackCandidate: SubtitleTrackCandidate {
        let isExt: Bool
        let avIdx: Int?
        switch selection {
        case .embedded(let idx):
            isExt = false
            avIdx = idx
        case .remoteExternal, .localExternal:
            isExt = true
            avIdx = nil
        case .off:
            isExt = false
            avIdx = nil
        }
        return SubtitleTrackCandidate(
            id: id,
            language: language,
            title: label,
            codec: codec ?? externalItem?.codec,
            isExternal: isExt,
            embyIndex: embyIndex,
            avStreamIndex: avIdx,
            isDefault: isDefault
        )
    }

    func toPreference() -> SubtitleTrackPreference {
        let localPath: String?
        let isExt: Bool
        switch selection {
        case .off:
            return .disabled
        case .localExternal(let url):
            localPath = url.path
            isExt = true
        case .remoteExternal:
            localPath = nil
            isExt = true
        case .embedded:
            localPath = nil
            isExt = false
        }
        return SubtitleTrackPreference(
            isDisabled: false,
            language: language,
            titleHint: label,
            codec: codec ?? externalItem?.codec,
            isExternal: isExt,
            embyStreamIndex: embyIndex,
            localFilePath: localPath
        )
    }
}

/// Sleek mini volume slider with white track and circular thumb
struct MiniVolumeSlider: View {
    @Binding var volume: Float
    @Binding var isMuted: Bool
    let onChange: (Float) -> Void
    var onDragStateChanged: (Bool) -> Void = { _ in }

    @State private var draftVolume: Float? = nil
    @State private var isDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let activeVolume = draftVolume ?? volume
            let ratio = CGFloat((isMuted && draftVolume == nil) ? 0 : max(0, min(1, activeVolume)))
            let filledW = w * ratio
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: 3.5)

                Capsule()
                    .fill(Color.white)
                    .frame(width: max(3.5, filledW), height: 3.5)

                Circle()
                    .fill(Color.white)
                    .frame(width: 10, height: 10)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .offset(x: min(max(0, filledW - 5), w - 10))
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        if !isDragging {
                            isDragging = true
                            onDragStateChanged(true)
                        }
                        let r = Float(max(0.0, min(1.0, val.location.x / max(1.0, w))))
                        draftVolume = r
                        onChange(r)
                    }
                    .onEnded { val in
                        let r = Float(max(0.0, min(1.0, val.location.x / max(1.0, w))))
                        volume = r
                        isMuted = (r == 0)
                        draftVolume = nil
                        isDragging = false
                        onChange(r)
                        onDragStateChanged(false)
                    }
            )
        }
        .frame(width: 55, height: 16)
    }
}

/// Non-observable reference box for high-frequency player control timers/timestamps and hidden-HUD
/// playback state so mouse motion and 4Hz ticks never trigger unnecessary SwiftUI body re-evaluations.
final class PlayerAutoHideBox {
    var autoHideTask: Task<Void, Never>? = nil
    var autoHideDeadlineUptime: TimeInterval = 0
    var lastMouseMoveTimestamp: TimeInterval = 0
    var liveCurrentTime: Double = 0
    var liveBufferedAheadSeconds: Double = 0
    var lastObservedPos: Double = -1.0
    var lastObservedPosUptime: TimeInterval = 0
    var lastRecordedPosition: Double = -10
    var healthPolicy = PlaybackHealthPolicy()
    let sleepInhibitor = PlaybackSleepInhibitor()
    let audioRouteCoordinator = PlaybackAudioRouteCoordinator()
    var pendingRouteRebuildOnOpenGeneration: Int? = nil
    var lastPublishedNowPlayingDuration: Double = 0
    var pendingEpisodeSwitchItemId: String? = nil
    var episodeQueueHydrationTask: Task<Void, Never>? = nil
    var isHoveringTopBar: Bool = false
    var isHoveringBottomBar: Bool = false
    var isHoveringSideBar: Bool = false
    var isHoveringDrawer: Bool = false
    var isScrubbing: Bool = false
    var isDraggingVolume: Bool = false
    var subtitleRedrawGeneration: UInt64 = 0
    var pendingCoalescedSeekTarget: Double? = nil
    var coalescedSeekTask: Task<Void, Never>? = nil
    var lineReloadTask: Task<Void, Never>? = nil
    var triedFallbackURLs: Set<String> = []
    var fallbackAttemptCount: Int = 0
    var fallbackBaseHeaders: [String: String]? = nil
    var fallbackBaseOriginURL: URL? = nil
    var isUsingFallbackCandidate: Bool = false
    var startupAttemptCount: Int = 0
    var startupAuthStripped: Bool = false
    var startupRouteFailureSummaries: [String] = []
    var didSendTraktStopForCurrentItem: Bool = false
    weak var hostWindow: NSWindow? = nil
}

struct PlayerHostWindowFinder: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            onWindow(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            onWindow(win)
        }
    }
}

struct PlayerConsoleIconButton: View {
    let systemImage: String
    var fontSize: CGFloat = 14
    var fontWeight: Font.Weight = .semibold
    var size: CGFloat = 30
    var prominent: Bool = false
    var isDisabled: Bool = false
    var tooltip: String = ""
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            let fillOpacity: Double = {
                if isDisabled { return 0.0 }
                if prominent { return isHovered ? 0.18 : 0.0 }
                return isHovered ? 0.16 : 0.0
            }()
            let strokeOpacity: Double = {
                if isDisabled { return 0.0 }
                if prominent { return isHovered ? 0.24 : 0.0 }
                return isHovered ? 0.18 : 0.0
            }()
            ZStack {
                Circle()
                    .fill(Color.white.opacity(fillOpacity))
                Circle()
                    .strokeBorder(Color.white.opacity(strokeOpacity), lineWidth: 0.75)
                Image(systemName: systemImage)
                    .font(.system(size: fontSize, weight: fontWeight))
                    .foregroundStyle(isDisabled ? .white.opacity(0.32) : .white)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

enum PlayerHUDMenuChrome {
    static let diameter: CGFloat = 28

    static func fillColor(isHovered: Bool, isHighlighted: Bool = false, accentColor: Color = .clear) -> Color {
        if isHighlighted {
            return accentColor.opacity(isHovered ? 0.28 : 0.16)
        }
        return Color.white.opacity(isHovered ? 0.18 : 0.06)
    }

    static func strokeColor(isHovered: Bool, isHighlighted: Bool = false, accentColor: Color = .clear) -> Color {
        if isHighlighted {
            return accentColor.opacity(isHovered ? 1.0 : 0.88)
        }
        return Color.white.opacity(isHovered ? 0.62 : 0.28)
    }

    static func strokeWidth(isHovered: Bool, isHighlighted: Bool = false) -> CGFloat {
        if isHighlighted { return 1.15 }
        return isHovered ? 1.0 : 0.9
    }

    static func foregroundColor(
        isHovered: Bool,
        isHighlighted: Bool = false,
        isDimmed: Bool = false,
        accentColor: Color = .clear
    ) -> Color {
        if isHighlighted { return accentColor }
        if isHovered { return .white }
        return Color.white.opacity(isDimmed ? 0.72 : 0.94)
    }
}

private struct PlayerCircleMenuVisual<Content: View>: View {
    @ViewBuilder let content: () -> Content
    let isDimmed: Bool
    let hoverBox: DonbyMenuHoverBox
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Circle()
                .fill(PlayerHUDMenuChrome.fillColor(isHovered: isHovered))
            Circle()
                .strokeBorder(
                    PlayerHUDMenuChrome.strokeColor(isHovered: isHovered),
                    lineWidth: PlayerHUDMenuChrome.strokeWidth(isHovered: isHovered)
                )
            content()
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(PlayerHUDMenuChrome.foregroundColor(isHovered: isHovered, isDimmed: isDimmed))
        }
        .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .animation(.easeOut(duration: 0.14), value: isDimmed)
        .onAppear {
            hoverBox.onHoverChange = { isHovered = $0 }
            isHovered = hoverBox.isHovered
        }
    }
}

struct PlayerCircleMenu<Content: View, MenuItems: View>: View {
    let tooltip: String
    var isDimmed: Bool = false
    @ViewBuilder let content: () -> Content
    @ViewBuilder let menuItems: () -> MenuItems
    @State private var hoverBox = DonbyMenuHoverBox()

    var body: some View {
        ZStack {
            PlayerCircleMenuVisual(content: content, isDimmed: isDimmed, hoverBox: hoverBox)
                .allowsHitTesting(false)

            Menu {
                menuItems()
            } label: {
                Color.clear
                    .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
            .contentShape(Circle())
            .onHover { hoverBox.setHovered($0) }
        }
        .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
        .help(tooltip)
    }
}

enum PlayerPlaybackSpeedFormatter {
    static func shortLabel(for rate: Float) -> String {
        let clamped = rate.isFinite ? min(max(Double(rate), 0.25), 4.0) : 1.0
        let rounded = (clamped * 100.0).rounded() / 100.0
        if abs(rounded - rounded.rounded()) < 0.005 {
            return "\(Int(rounded.rounded()))x"
        }
        if abs(rounded * 10.0 - (rounded * 10.0).rounded()) < 0.005 {
            return String(format: "%.1fx", rounded)
        }
        return String(format: "%.2fx", rounded)
    }

    static func menuItemLabel(for rate: Double) -> String {
        L10n.f("player.menu.speed.item", "%.3gx 倍速", rate)
    }
}

private struct PlayerSpeedPillVisual: View {
    let label: String
    let accentColor: Color
    let isModified: Bool
    let hoverBox: DonbyMenuHoverBox
    @State private var isHovered = false

    var body: some View {
        let isCompact = label.count <= 2
        ZStack {
            Capsule()
                .fill(PlayerHUDMenuChrome.fillColor(isHovered: isHovered, isHighlighted: isModified, accentColor: accentColor))
            Capsule()
                .strokeBorder(
                    PlayerHUDMenuChrome.strokeColor(isHovered: isHovered, isHighlighted: isModified, accentColor: accentColor),
                    lineWidth: PlayerHUDMenuChrome.strokeWidth(isHovered: isHovered, isHighlighted: isModified)
                )
            Text(label)
                .font(.system(size: isCompact ? 11.0 : 10.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(
                    PlayerHUDMenuChrome.foregroundColor(
                        isHovered: isHovered,
                        isHighlighted: isModified,
                        accentColor: accentColor
                    )
                )
                .padding(.horizontal, isCompact ? 0 : 7.5)
        }
        .frame(
            minWidth: PlayerHUDMenuChrome.diameter,
            minHeight: PlayerHUDMenuChrome.diameter,
            maxHeight: PlayerHUDMenuChrome.diameter
        )
        .fixedSize(horizontal: true, vertical: false)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isModified)
        .onAppear {
            hoverBox.onHoverChange = { isHovered = $0 }
            isHovered = hoverBox.isHovered
        }
    }
}

struct PlayerSpeedCircleMenu<MenuItems: View>: View {
    let playbackSpeed: Float
    let accentColor: Color
    @ViewBuilder let menuItems: () -> MenuItems
    @State private var hoverBox = DonbyMenuHoverBox()

    var body: some View {
        let label = PlayerPlaybackSpeedFormatter.shortLabel(for: playbackSpeed)
        let isModified = abs(playbackSpeed - 1.0) > 0.01
        let tooltip = "\(L10n.t("player.hud.speed", "播放速度")) · \(label)"

        PlayerSpeedPillVisual(
            label: label,
            accentColor: accentColor,
            isModified: isModified,
            hoverBox: hoverBox
        )
        .allowsHitTesting(false)
        .overlay {
            Menu {
                menuItems()
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .onHover { hoverBox.setHovered($0) }
        }
        .contentShape(Capsule())
        .help(tooltip)
    }
}

/// Custom Liquid Glass video scrubber with real-time ahead-of-playhead buffered progress indicator
struct PlayerTimelineScrubberView: View {
    let currentTime: Double
    let bufferedAheadSeconds: Double
    let duration: Double
    let accentColor: Color
    let previewEngine: PlayerTimelinePreviewEngine
    @Binding var isScrubbing: Bool
    @Binding var scrubTime: Double
    let formatTime: (Double) -> String
    let onScrubbingChanged: (Bool) -> Void
    let onCommitSeek: (Double) -> Void

    @State private var isHovered: Bool = false
    @State private var hoverTime: Double? = nil
    @State private var hoverX: CGFloat = 0

    private var safeDuration: Double { max(1.0, duration) }
    private var displayedTime: Double { isScrubbing ? scrubTime : currentTime }
    private var playedRatio: CGFloat {
        CGFloat(max(0.0, min(1.0, displayedTime / safeDuration)))
    }
    private var bufferedRatio: CGFloat {
        let target = max(displayedTime, currentTime + max(0.0, bufferedAheadSeconds))
        return CGFloat(max(Double(playedRatio), min(1.0, target / safeDuration)))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1.0, geo.size.width)
            let trackHeight: CGFloat = (isHovered || isScrubbing) ? 5.0 : 3.5
            let knobSize: CGFloat = (isHovered || isScrubbing) ? 14.0 : 12.0
            let knobRadius = knobSize * 0.5
            let travelWidth = max(1.0, width - knobSize)

            let knobCenter = knobRadius + playedRatio * travelWidth
            let knobOffset = knobCenter - knobRadius
            let playedTrackWidth = min(width, max(trackHeight, knobCenter))
            let rawBufferedWidth = bufferedRatio >= 0.999 ? width : min(width, knobRadius + bufferedRatio * travelWidth)
            let bufferedTrackWidth = max(playedTrackWidth, rawBufferedWidth)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    // 1. Unbuffered dark background track
                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: width, height: trackHeight)

                    // 2. Cached / Buffered progress indicator ahead of playhead
                    if bufferedTrackWidth > playedTrackWidth {
                        Rectangle()
                            .fill(Color.white.opacity(0.45))
                            .frame(width: bufferedTrackWidth, height: trackHeight)
                            .animation(.easeOut(duration: 0.20), value: bufferedRatio)
                    }

                    // 3. Played progress segment (solid white)
                    if playedTrackWidth > 0 {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: playedTrackWidth, height: trackHeight)
                    }
                }
                .frame(width: width, height: trackHeight)
                .clipShape(Capsule())

                // 4. Circular playhead thumb (solid white circle with shadow)
                Circle()
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.55), radius: 3, y: 1)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: knobOffset)
            }
            .frame(width: width, height: geo.size.height)
            .overlay(alignment: .topLeading) {
                if let previewTime = isScrubbing ? scrubTime : hoverTime {
                    let previewX = isScrubbing ? knobCenter : hoverX
                    PlayerScrubberPreviewOverlayView(
                        previewEngine: previewEngine,
                        previewTime: previewTime,
                        previewX: previewX,
                        scrubberWidth: width,
                        formatTime: formatTime
                    )
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    if !isHovered {
                        withAnimation(.easeOut(duration: 0.14)) { isHovered = true }
                    }
                    if hoverTime == nil || abs(loc.x - hoverX) >= 1.5 {
                        let ratio = travelWidth > 0 ? max(0.0, min(1.0, Double((loc.x - knobRadius) / travelWidth))) : 0.0
                        let target = ratio * safeDuration
                        hoverX = loc.x
                        hoverTime = target
                        if !isScrubbing {
                            previewEngine.requestPreview(at: target, duration: safeDuration)
                        }
                    }
                case .ended:
                    if isHovered {
                        withAnimation(.easeOut(duration: 0.14)) { isHovered = false }
                    }
                    hoverTime = nil
                    if !isScrubbing {
                        previewEngine.clearHoverPreview()
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isScrubbing {
                            isScrubbing = true
                            onScrubbingChanged(true)
                        }
                        let ratio = travelWidth > 0 ? max(0.0, min(1.0, Double((value.location.x - knobRadius) / travelWidth))) : 0.0
                        let target = ratio * safeDuration
                        scrubTime = target
                        previewEngine.requestPreview(at: target, duration: safeDuration)
                    }
                    .onEnded { value in
                        let ratio = travelWidth > 0 ? max(0.0, min(1.0, Double((value.location.x - knobRadius) / travelWidth))) : 0.0
                        let target = ratio * safeDuration
                        scrubTime = target
                        isScrubbing = false
                        onScrubbingChanged(false)
                        // Cancel in-flight preview Range fetches so they never compete with the seek target for H2 lanes.
                        previewEngine.clearHoverPreview()
                        onCommitSeek(target)
                    }
            )
        }
        .frame(height: 20)
        .onDisappear {
            previewEngine.clearHoverPreview()
        }
    }
}

final class OpeningPlayerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var aborted = false

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    func setHandle(_ handle: OpaquePointer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if aborted { return false }
        self.handle = handle
        return true
    }

    func abort() {
        lock.lock()
        aborted = true
        let currentHandle = handle
        lock.unlock()
        if let currentHandle {
            dk_player_request_abort(currentHandle)
        }
    }

    func clear() {
        lock.lock()
        handle = nil
        lock.unlock()
    }
}

enum TracksDrawerSection: String, CaseIterable, Identifiable {
    case tracks = "选择轨道"
    case style = "样式与对齐"
    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .tracks: return L10n.t("player.tracks.section.tracks", "选择轨道")
        case .style: return L10n.t("player.tracks.section.style", "样式与对齐")
        }
    }
}

struct SubtitleAlignUndoState {
    let primaryDelay: Double
    let secondaryDelay: Double
    let secondaryTimeScale: Double
    let wasSecondaryAligned: Bool
    let label: String
}

/// Renders up to 5 high-priority subtitle tracks inline and folds remaining tracks into a "More Subtitles" submenu.
struct PlayerSubtitleTrackMenuItems: View {
    let options: [PlayerSubtitleTrackOption]
    let selected: PlayerSubtitleSelection
    let includeBadge: Bool
    let onSelect: (PlayerSubtitleTrackOption) -> Void

    private var partition: SubtitleMenuPartition {
        SubtitleMenuPartitioner.partition(
            candidates: options.map(\.trackCandidate),
            selectedIndex: options.firstIndex(where: { $0.selection == selected })
        )
    }

    var body: some View {
        let part = partition
        ForEach(part.expandedIndices, id: \.self) { idx in
            trackToggle(options[idx])
        }
        if !part.overflowIndices.isEmpty {
            Menu(L10n.f("subtitle.menu.more_tracks", "更多字幕 (%d)", part.overflowIndices.count)) {
                ForEach(part.overflowIndices, id: \.self) { idx in
                    trackToggle(options[idx])
                }
            }
        }
    }

    private func trackToggle(_ option: PlayerSubtitleTrackOption) -> some View {
        let title: String
        if includeBadge, let badge = option.badge, !badge.isEmpty {
            title = "\(option.label) [\(badge)]"
        } else {
            title = option.label
        }
        return Toggle(
            title,
            isOn: Binding(
                get: { selected == option.selection },
                set: { _ in onSelect(option) }
            )
        )
    }
}
