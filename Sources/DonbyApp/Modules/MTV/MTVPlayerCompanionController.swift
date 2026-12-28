#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import SwiftUI
import Combine
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyMTVModule

// MARK: - Chapter Slice Bookmark Persistence & Wave 2 Notification Bridge

public extension Notification.Name {
    /// Posted whenever a chapter slice bookmark is added or removed from the player Setlist drawer.
    /// Wave 2 `MTVPlaylistStore` can observe this notification or read `mtv_chapter_bookmarks.v1.json`.
    static let donbyMTVChapterBookmarkDidChange = Notification.Name("com.don.Donby.mtv.chapterBookmarkDidChange")
}

public struct MTVChapterSliceBookmark: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let itemId: String
    public let itemTitle: String
    public let artist: String?
    public let chapterIndex: Int
    public let chapterTitle: String
    public let startSeconds: Double
    public let endSeconds: Double?
    public let createdAt: Date

    public init(id: String, itemId: String, itemTitle: String, artist: String?, chapterIndex: Int, chapterTitle: String, startSeconds: Double, endSeconds: Double?, createdAt: Date = Date()) {
        self.id = id; self.itemId = itemId; self.itemTitle = itemTitle; self.artist = artist
        self.chapterIndex = chapterIndex; self.chapterTitle = chapterTitle
        self.startSeconds = startSeconds; self.endSeconds = endSeconds; self.createdAt = createdAt
    }
}

@MainActor
public final class MTVChapterBookmarkStore {
    public static let shared = MTVChapterBookmarkStore()

    private var cachedBookmarks: [MTVChapterSliceBookmark]?

    private init() {}

    public var storageURL: URL {
        DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
            .appendingPathComponent("mtv_chapter_bookmarks.v1.json", isDirectory: false)
    }

    public func allBookmarks() -> [MTVChapterSliceBookmark] {
        if let cachedBookmarks {
            return cachedBookmarks
        }
        let url = storageURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([MTVChapterSliceBookmark].self, from: data) else {
            cachedBookmarks = []
            return []
        }
        cachedBookmarks = decoded
        return decoded
    }

    public func favoritedIds(forItemId itemId: String) -> Set<String> {
        Set(allBookmarks().filter { $0.itemId == itemId }.map(\.id))
    }

    @discardableResult
    public func toggle(_ bookmark: MTVChapterSliceBookmark) -> Bool {
        var list = allBookmarks()
        let added: Bool
        if let existingIndex = list.firstIndex(where: { $0.id == bookmark.id }) {
            list.remove(at: existingIndex)
            added = false
        } else {
            list.insert(bookmark, at: 0)
            added = true
        }
        cachedBookmarks = list
        persist(list)

        var userInfo: [String: Any] = [
            "action": added ? "added" : "removed",
            "bookmarkId": bookmark.id,
            "itemId": bookmark.itemId,
            "chapterIndex": bookmark.chapterIndex,
            "chapterTitle": bookmark.chapterTitle,
            "startSeconds": bookmark.startSeconds
        ]
        if let endSeconds = bookmark.endSeconds {
            userInfo["endSeconds"] = endSeconds
        }
        NotificationCenter.default.post(
            name: .donbyMTVChapterBookmarkDidChange,
            object: bookmark,
            userInfo: userInfo
        )
        return added
    }

    private func persist(_ list: [MTVChapterSliceBookmark]) {
        let url = storageURL
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(list)
            try data.write(to: url, options: .atomic)
        } catch {
            DonbyLogger.shared.log(
                "MTV 章节切片收藏保存失败: \(error.localizedDescription)",
                level: .warning,
                subsystem: "MTV"
            )
        }
    }
}

// MARK: - Isolated 1Hz Clock Slice for Audio Stage & Mini Window

/// Isolated observable clock updated only while Pure-Listen Stage or Mini Floating Window is visible,
/// keeping normal video playback free of extra SwiftUI invalidations.
@MainActor
public final class MTVCompanionClockStore: ObservableObject {
    @Published public var elapsedSeconds: Double = 0
    @Published public var durationSeconds: Double = 0
}

// MARK: - MTV Player Companion Controller

@MainActor
public final class MTVPlayerCompanionController: ObservableObject, DonbyPlayerCompanion {
    public let server: EmbyServerConfig
    public weak var appState: AppState?
    private let notifyHost: () -> Void

    public let clock = MTVCompanionClockStore()

    @Published public private(set) var tracks: [MTVChapterTrack] = []
    @Published public private(set) var activeChapterIndex: Int? = nil
    @Published public var isSingleChapterLoopEnabled: Bool = false
    @Published public var isPureAudioStageEnabled: Bool = false
    @Published public var isMiniFloatingModeEnabled: Bool = false
    @Published public private(set) var favoritedChapterIds: Set<String> = []
    @Published public private(set) var isAudioOnlyMedia: Bool = false
    @Published public private(set) var isMTVConcertContext: Bool = false
    @Published public private(set) var currentItem: EmbyItem? = nil
    @Published public private(set) var currentMediaSource: MediaSourceInfo? = nil
    @Published public private(set) var isCurrentlyPlaying: Bool = false

    private var rawKernelChapters: [PlaybackChapterItem] = []
    private var mediaDurationSeconds: Double = 0
    private var livePositionSeconds: Double = 0
    private var loopLockedChapterIndex: Int? = nil
    private var lastLoopSeekUptime: TimeInterval = 0
    private var lastClockPushUptime: TimeInterval = 0
    private var didHideMainPlayerWindowForMini: Bool = false

    private var pauseAndGetPosition: (() -> Double)?
    private var playDriver: (() -> Void)?
    private var pauseDriver: (() -> Void)?
    private var seekAccurateDriver: ((Double) -> Void)?
    private var setRateDriver: ((Float) -> Void)?
    private var switchMediaDriver: ((EmbyItem, ResolvedPlaybackResource, Double) -> Void)?
    private var snapshotProvider: (() -> DonbyPlayerStateSnapshot)?

    private lazy var miniFloatingController = MTVMiniFloatingPlayerController(controller: self)

    public init(server: EmbyServerConfig, appState: AppState, notifyHost: @escaping () -> Void) {
        self.server = server
        self.appState = appState
        self.notifyHost = notifyHost
    }

    // MARK: - DonbyPlayerCompanion Capabilities

    public var showsCompanionDrawerTab: Bool { false }

    public var showsSetlistDrawerTab: Bool {
        !tracks.isEmpty || isAudioOnlyMedia || isMTVConcertContext
    }

    public var activeChapter: MTVChapterTrack? {
        guard let idx = activeChapterIndex, tracks.indices.contains(idx) else { return nil }
        return tracks[idx]
    }

    public var resolvedArtistName: String? {
        if let chapterArtist = activeChapter?.artist?.trimmingCharacters(in: .whitespacesAndNewlines),
           !chapterArtist.isEmpty {
            return chapterArtist
        }
        if let series = currentItem?.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !series.isEmpty {
            return series
        }
        if let people = currentItem?.people,
           let first = people.map({ $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
            return first
        }
        if let studio = currentItem?.studios?.first?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !studio.isEmpty {
            return studio
        }
        return nil
    }

    public var resolvedAudioSpecBadge: String? {
        let streams = currentMediaSource?.mediaStreams ?? currentItem?.mediaStreams ?? []
        guard let audio = streams.first(where: { $0.type?.lowercased() == "audio" }) else {
            if let container = (currentMediaSource?.container ?? currentItem?.container)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !container.isEmpty {
                return container.uppercased()
            }
            return nil
        }
        var parts: [String] = []
        if let codec = audio.codec?.trimmingCharacters(in: .whitespacesAndNewlines), !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if let sr = audio.sampleRate, sr > 0 {
            let khz = Double(sr) / 1000.0
            parts.append(khz.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(khz))kHz" : String(format: "%.1fkHz", khz))
        }
        if let channels = audio.channels, channels > 2 {
            parts.append(channels == 6 ? "5.1" : (channels == 8 ? "7.1" : "\(channels)ch"))
        } else if let layout = audio.channelLayout?.trimmingCharacters(in: .whitespacesAndNewlines), !layout.isEmpty {
            parts.append(layout)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Driver Binding & Lifecycle

    public func bindDriver(
        pauseAndGetPosition: @escaping () -> Double,
        play: @escaping () -> Void,
        pause: @escaping () -> Void,
        seekAccurate: @escaping (Double) -> Void,
        setRate: @escaping (Float) -> Void,
        switchMedia: @escaping (EmbyItem, ResolvedPlaybackResource, Double) -> Void,
        snapshot: @escaping () -> DonbyPlayerStateSnapshot
    ) {
        self.pauseAndGetPosition = pauseAndGetPosition
        self.playDriver = play
        self.pauseDriver = pause
        self.seekAccurateDriver = seekAccurate
        self.setRateDriver = setRate
        self.switchMediaDriver = switchMedia
        self.snapshotProvider = snapshot
    }

    public func onAppear() {
        if let snap = snapshotProvider?() {
            isCurrentlyPlaying = snap.isPlaying
            livePositionSeconds = snap.liveCurrentTime
        }
    }

    public func onMediaOrFirstFrameChanged(
        item: EmbyItem,
        mediaSource: MediaSourceInfo,
        enableDanmaku: Bool,
        hasRenderedFirstFrame: Bool
    ) async {
        let didSwitchMedia = (currentItem?.id != item.id) || (currentMediaSource?.id != mediaSource.id)
        let prevShowsSetlist = showsSetlistDrawerTab

        currentItem = item
        currentMediaSource = mediaSource

        let detectedAudioOnly = Self.detectAudioOnly(item: item, mediaSource: mediaSource)
        let detectedConcert = Self.detectMTVConcertContext(item: item, mediaSource: mediaSource, isAudioOnly: detectedAudioOnly)

        isAudioOnlyMedia = detectedAudioOnly
        isMTVConcertContext = detectedConcert

        if item.durationSeconds > 1 && mediaDurationSeconds <= 1 {
            mediaDurationSeconds = item.durationSeconds
            clock.durationSeconds = item.durationSeconds
        }

        if didSwitchMedia {
            activeChapterIndex = nil
            isSingleChapterLoopEnabled = false
            loopLockedChapterIndex = nil
            lastLoopSeekUptime = 0
            isPureAudioStageEnabled = detectedAudioOnly
            favoritedChapterIds = MTVChapterBookmarkStore.shared.favoritedIds(forItemId: item.id)
            rebuildNormalizedTracks()
        } else if tracks.isEmpty, let embyChapters = item.chapters, !embyChapters.isEmpty {
            rebuildNormalizedTracks()
        }

        if prevShowsSetlist != showsSetlistDrawerTab || didSwitchMedia {
            notifyHost()
        }
    }

    public func onChaptersUpdated(_ chapters: [PlaybackChapterItem], durationSeconds: Double) {
        let prevShowsSetlist = showsSetlistDrawerTab
        let prevTracks = tracks
        let prevActiveIndex = activeChapterIndex

        rawKernelChapters = chapters
        if durationSeconds.isFinite && durationSeconds > 1 {
            mediaDurationSeconds = durationSeconds
            clock.durationSeconds = durationSeconds
        }

        rebuildNormalizedTracks()

        if let itemId = currentItem?.id, !itemId.isEmpty {
            favoritedChapterIds = MTVChapterBookmarkStore.shared.favoritedIds(forItemId: itemId)
        }

        if prevShowsSetlist != showsSetlistDrawerTab
            || prevTracks != tracks
            || prevActiveIndex != activeChapterIndex {
            notifyHost()
        }
    }

    public func onProgressTick(
        nowUptime: TimeInterval,
        livePos: Double,
        isPlaying: Bool,
        hasRenderedFirstFrame: Bool,
        isOpeningMedia: Bool,
        isWaitingForSeekOrBuffer: Bool,
        didHandlePlaybackEnded: Bool,
        playbackSpeed: Float
    ) {
        livePositionSeconds = max(0, livePos)
        if isCurrentlyPlaying != isPlaying {
            isCurrentlyPlaying = isPlaying
        }

        if isPureAudioStageEnabled || isMiniFloatingModeEnabled {
            if (nowUptime - lastClockPushUptime) >= 0.45 || abs(clock.elapsedSeconds - livePositionSeconds) >= 1.2 {
                lastClockPushUptime = nowUptime
                clock.elapsedSeconds = livePositionSeconds
                if mediaDurationSeconds > 1 && abs(clock.durationSeconds - mediaDurationSeconds) > 0.5 {
                    clock.durationSeconds = mediaDurationSeconds
                }
            }
        }

        guard !isOpeningMedia && !didHandlePlaybackEnded else { return }
        guard !tracks.isEmpty else { return }

        let resolvedIdx = resolveChapterIndex(at: livePositionSeconds)

        if isSingleChapterLoopEnabled {
            let lockedIdx = loopLockedChapterIndex ?? activeChapterIndex ?? resolvedIdx
            if let lockedIdx, tracks.indices.contains(lockedIdx) {
                let chapter = tracks[lockedIdx]
                let effectiveEnd = resolvedEndSeconds(forChapterAt: lockedIdx)
                if isPlaying && !isWaitingForSeekOrBuffer,
                   let endSec = effectiveEnd,
                   endSec > chapter.startSeconds + 1.0,
                   livePositionSeconds >= (endSec - 0.35),
                   (nowUptime - lastLoopSeekUptime) >= 0.75 {
                    lastLoopSeekUptime = nowUptime
                    if activeChapterIndex != lockedIdx {
                        activeChapterIndex = lockedIdx
                    }
                    seekAccurateDriver?(chapter.startSeconds)
                    return
                }
            }
        }

        if resolvedIdx != activeChapterIndex {
            activeChapterIndex = resolvedIdx
            if isSingleChapterLoopEnabled && loopLockedChapterIndex == nil {
                loopLockedChapterIndex = resolvedIdx
            }
            notifyHost()
        }
    }

    public func onPlaybackEnded(livePos: Double, playbackSpeed: Float) {
        isCurrentlyPlaying = false
        guard isSingleChapterLoopEnabled,
              let loopIdx = loopLockedChapterIndex ?? activeChapterIndex,
              tracks.indices.contains(loopIdx) else { return }
        let chapter = tracks[loopIdx]
        lastLoopSeekUptime = ProcessInfo.processInfo.systemUptime
        seekAccurateDriver?(chapter.startSeconds)
        playDriver?()
    }

    public func onLocalPlayPauseChanged(isPlaying: Bool, livePos: Double, playbackSpeed: Float) {
        livePositionSeconds = max(0, livePos)
        if isCurrentlyPlaying != isPlaying {
            isCurrentlyPlaying = isPlaying
        }
    }

    public func onLocalSeek(seconds: Double, isPlaying: Bool, playbackSpeed: Float) {
        livePositionSeconds = max(0, seconds)
        if isPureAudioStageEnabled || isMiniFloatingModeEnabled {
            clock.elapsedSeconds = livePositionSeconds
        }
        guard !tracks.isEmpty else { return }
        let resolvedIdx = resolveChapterIndex(at: livePositionSeconds)
        if isSingleChapterLoopEnabled {
            loopLockedChapterIndex = resolvedIdx
        }
        if resolvedIdx != activeChapterIndex {
            activeChapterIndex = resolvedIdx
            notifyHost()
        }
    }

    public func onLocalRateChanged(rate: Double, isPlaying: Bool, livePos: Double) {}

    public func onLocalEpisodeSwitched(assetId: String, positionSeconds: Double, playbackSpeed: Float) {
        rawKernelChapters = []
        tracks = []
        activeChapterIndex = nil
        isSingleChapterLoopEnabled = false
        loopLockedChapterIndex = nil
        lastLoopSeekUptime = 0
        notifyHost()
    }

    public func onPlayerClose() {
        miniFloatingController.close()
        isMiniFloatingModeEnabled = false
        didHideMainPlayerWindowForMini = false
    }

    // MARK: - Setlist Navigation & Controls

    public func jumpToChapter(at index: Int) {
        guard tracks.indices.contains(index) else { return }
        let chapter = tracks[index]
        activeChapterIndex = index
        if isSingleChapterLoopEnabled {
            loopLockedChapterIndex = index
        }
        lastLoopSeekUptime = ProcessInfo.processInfo.systemUptime
        livePositionSeconds = chapter.startSeconds
        clock.elapsedSeconds = chapter.startSeconds
        seekAccurateDriver?(chapter.startSeconds)
        if !(snapshotProvider?().isPlaying ?? isCurrentlyPlaying) {
            playDriver?()
        }
        notifyHost()
    }

    public func previousChapter() {
        guard !tracks.isEmpty else { return }
        let currentIdx = activeChapterIndex ?? resolveChapterIndex(at: livePositionSeconds) ?? 0
        if currentIdx > 0 {
            jumpToChapter(at: currentIdx - 1)
        } else {
            jumpToChapter(at: 0)
        }
    }

    public func nextChapter() {
        guard !tracks.isEmpty else { return }
        let currentIdx = activeChapterIndex ?? resolveChapterIndex(at: livePositionSeconds) ?? -1
        let targetIdx = currentIdx + 1
        if targetIdx < tracks.count {
            jumpToChapter(at: targetIdx)
        } else {
            jumpToChapter(at: 0)
        }
    }

    public func toggleSingleChapterLoop() {
        isSingleChapterLoopEnabled.toggle()
        if isSingleChapterLoopEnabled {
            loopLockedChapterIndex = activeChapterIndex ?? resolveChapterIndex(at: livePositionSeconds) ?? (tracks.isEmpty ? nil : 0)
            let name = activeChapter?.title ?? L10n.t("mtv.player.current_track", "当前曲目")
            appState?.showToast(
                L10n.f("mtv.player.toast.single_loop_on", "已开启单曲循环: %@", name),
                icon: "repeat.1"
            )
        } else {
            loopLockedChapterIndex = nil
            appState?.showToast(
                L10n.t("mtv.player.toast.single_loop_off", "已关闭单曲循环"),
                icon: "repeat"
            )
        }
        notifyHost()
    }

    public func togglePlayPause() {
        if snapshotProvider?().isPlaying ?? isCurrentlyPlaying { pauseDriver?() } else { playDriver?() }
    }

    public func togglePureAudioStage() {
        if isAudioOnlyMedia && isPureAudioStageEnabled {
            appState?.showToast(L10n.t("mtv.player.toast.audio_only_stage_locked", "纯音频媒体默认使用封面舞台模式"), icon: "headphones")
            return
        }
        isPureAudioStageEnabled.toggle()
        if isPureAudioStageEnabled {
            clock.elapsedSeconds = livePositionSeconds
            clock.durationSeconds = mediaDurationSeconds
            appState?.showToast(L10n.t("mtv.player.toast.pure_audio_on", "已切换至省电纯听模式"), icon: "headphones")
        } else {
            appState?.showToast(L10n.t("mtv.player.toast.pure_audio_off", "已返回视频画面"), icon: "play.rectangle")
        }
        notifyHost()
    }

    public func toggleMiniFloatingMode() {
        if isMiniFloatingModeEnabled { exitMiniFloatingMode(restoreMainWindow: true) } else { enterMiniFloatingMode() }
    }

    public func enterMiniFloatingMode() {
        guard !isMiniFloatingModeEnabled else { return }
        isMiniFloatingModeEnabled = true
        clock.elapsedSeconds = livePositionSeconds
        clock.durationSeconds = mediaDurationSeconds
        if let playerWindow = PlayerWindowController.shared.playerWindow, !playerWindow.styleMask.contains(.fullScreen) {
            playerWindow.orderOut(nil)
            didHideMainPlayerWindowForMini = true
        } else {
            didHideMainPlayerWindowForMini = false
        }
        miniFloatingController.present(appState: appState)
        notifyHost()
    }

    public func exitMiniFloatingMode(restoreMainWindow: Bool) {
        let wasEnabled = isMiniFloatingModeEnabled
        isMiniFloatingModeEnabled = false
        miniFloatingController.close()
        if restoreMainWindow && didHideMainPlayerWindowForMini, let playerWindow = PlayerWindowController.shared.playerWindow {
            playerWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        didHideMainPlayerWindowForMini = false
        if wasEnabled { notifyHost() }
    }

    public func bookmarkChapterSlice(_ track: MTVChapterTrack) {
        let bookmark = MTVChapterSliceBookmark(
            id: track.id,
            itemId: currentItem?.id ?? currentMediaSource?.id ?? "unknown",
            itemTitle: currentItem?.name ?? L10n.t("mtv.player.untitled_concert", "未命名演出"),
            artist: track.artist ?? resolvedArtistName,
            chapterIndex: track.index,
            chapterTitle: track.title,
            startSeconds: track.startSeconds,
            endSeconds: track.endSeconds
        )
        if MTVChapterBookmarkStore.shared.toggle(bookmark) {
            favoritedChapterIds.insert(track.id)
            appState?.showToast(L10n.f("mtv.player.toast.slice_favorited", "已收藏曲目切片: %@", track.title), icon: "heart.fill")
        } else {
            favoritedChapterIds.remove(track.id)
            appState?.showToast(L10n.f("mtv.player.toast.slice_unfavorited", "已取消收藏: %@", track.title), icon: "heart.slash")
        }
    }

    // MARK: - Now Playing & Remote Command Hooks

    public func makeNowPlayingTitleOverride() -> (title: String, subtitle: String?)? {
        if let chapter = activeChapter {
            let concertTitle = currentItem?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayTitle = (!concertTitle.isEmpty && !chapter.title.localizedCaseInsensitiveContains(concertTitle))
                ? "\(chapter.title) - \(concertTitle)" : chapter.title
            return (title: displayTitle, subtitle: resolvedArtistName ?? (concertTitle.isEmpty ? nil : concertTitle))
        }
        if isAudioOnlyMedia, let item = currentItem, !item.name.isEmpty {
            return (title: item.name, subtitle: resolvedArtistName)
        }
        return nil
    }

    public func handleRemoteTrackCommand(_ direction: Int) -> Bool {
        guard !tracks.isEmpty else { return false }
        let currentIdx = activeChapterIndex ?? resolveChapterIndex(at: livePositionSeconds) ?? 0
        if direction < 0 {
            if currentIdx > 0 { jumpToChapter(at: currentIdx - 1); return true }
            if (livePositionSeconds - tracks[0].startSeconds) > 3.0 { jumpToChapter(at: 0); return true }
            return false
        } else if direction > 0, currentIdx + 1 < tracks.count {
            jumpToChapter(at: currentIdx + 1)
            return true
        }
        return false
    }

    // MARK: - DonbyPlayerCompanion View Slots

    public func makeVideoOverlay(isEnabled: Bool, isPlaying: Bool, playbackRate: Double, timeProvider: @escaping () -> (Double, TimeInterval)) -> AnyView {
        AnyView(MTVPlayerAudioStageHostView(controller: self))
    }

    public func makeTopBarControls(activeDrawer: Binding<PlayerDrawerTab?>) -> AnyView {
        AnyView(MTVPlayerTopBarControlsView(controller: self, activeDrawer: activeDrawer))
    }

    public func makeContextMenuItems(activeDrawer: Binding<PlayerDrawerTab?>) -> AnyView {
        AnyView(MTVPlayerContextMenuItemsView(controller: self, activeDrawer: activeDrawer))
    }

    public func makeDrawerContent(accentTint: Color) -> AnyView { AnyView(EmptyView()) }

    public func makeSetlistDrawerContent(accentTint: Color) -> AnyView {
        AnyView(MTVPlayerSetlistDrawerView(controller: self, accentTint: accentTint))
    }

    public func wrapPlayerSheets(_ content: AnyView, currentItem: EmbyItem, currentMediaSource: MediaSourceInfo) -> AnyView {
        content
    }

    // MARK: - Internal Normalization & Detection Helpers

    private func rebuildNormalizedTracks() {
        let itemId = currentItem?.id ?? currentMediaSource?.id ?? "media"
        let effectiveDuration = mediaDurationSeconds > 1 ? mediaDurationSeconds : (currentItem?.durationSeconds ?? 0)
        let defaultArtist = resolvedArtistName

        let rawEntries: [(start: Double, end: Double?, title: String)]
        if !rawKernelChapters.isEmpty {
            rawEntries = rawKernelChapters.map { (max(0, $0.startSeconds), $0.endSeconds > $0.startSeconds + 0.05 ? $0.endSeconds : nil, $0.title) }
        } else if let embyChapters = currentItem?.chapters, !embyChapters.isEmpty {
            rawEntries = embyChapters.map { (max(0, $0.startSeconds), nil, $0.name ?? "") }
        } else {
            tracks = []
            activeChapterIndex = nil
            return
        }

        let sorted = rawEntries.sorted { $0.start < $1.start }
        var normalized: [MTVChapterTrack] = []
        normalized.reserveCapacity(sorted.count)
        for (idx, entry) in sorted.enumerated() {
            if let last = normalized.last, abs(entry.start - last.startSeconds) < 0.05 { continue }
            let nextStart: Double? = (idx + 1 < sorted.count) ? max(entry.start, sorted[idx + 1].start) : nil
            let end: Double? = entry.end
                ?? (nextStart.flatMap { $0 > entry.start + 0.05 ? $0 : nil })
                ?? (effectiveDuration > entry.start + 0.05 ? effectiveDuration : nil)
            let rawTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let stableIndex = normalized.count
            let cleanTitle = rawTitle.isEmpty ? L10n.f("mtv.player.chapter_fallback", "曲目 %d", stableIndex + 1) : rawTitle
            normalized.append(MTVChapterTrack(
                id: Self.chapterStableId(itemId: itemId, index: stableIndex, startSeconds: entry.start),
                index: stableIndex,
                title: cleanTitle,
                artist: defaultArtist,
                startSeconds: entry.start,
                endSeconds: end
            ))
        }
        tracks = normalized
        activeChapterIndex = resolveChapterIndex(at: livePositionSeconds)
    }

    private func resolveChapterIndex(at position: Double) -> Int? {
        guard !tracks.isEmpty else { return nil }
        let clampedPos = max(0, position)
        var matched: Int? = nil
        for idx in tracks.indices {
            if clampedPos + 0.08 >= tracks[idx].startSeconds {
                matched = idx
            } else {
                break
            }
        }
        return matched ?? 0
    }

    private func resolvedEndSeconds(forChapterAt index: Int) -> Double? {
        guard tracks.indices.contains(index) else { return nil }
        if let end = tracks[index].endSeconds, end > tracks[index].startSeconds {
            return end
        }
        if index + 1 < tracks.count {
            return tracks[index + 1].startSeconds
        }
        if mediaDurationSeconds > tracks[index].startSeconds {
            return mediaDurationSeconds
        }
        return nil
    }

    static func chapterStableId(itemId: String, index: Int, startSeconds: Double) -> String {
        let tenths = Int((max(0, startSeconds) * 10.0).rounded())
        return "\(itemId)#ch-\(index)-\(tenths)"
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static let audioOnlyExtensions: Set<String> = [
        "flac", "mp3", "m4a", "aac", "alac", "wav", "aiff", "aif",
        "ogg", "opus", "dsf", "dff", "wma", "ape", "wv", "mka"
    ]

    private static let coverImageCodecs: Set<String> = [
        "mjpeg", "png", "jpeg", "jpg", "bmp", "webp", "gif"
    ]

    private static let concertKeywords: [String] = [
        "演唱会", "演唱會", "音乐会", "音樂會", "巡演", "现场", "現場",
        "concert", "live", "unplugged", "mtv", "music video", "tour"
    ]

    static func detectAudioOnly(item: EmbyItem, mediaSource: MediaSourceInfo) -> Bool {
        let itemType = (item.type ?? "").lowercased()
        if itemType == "audio" || itemType == "musicalbum" || itemType == "audiobook" { return true }
        let streams = mediaSource.mediaStreams ?? item.mediaStreams ?? []
        if !streams.isEmpty {
            let hasAudio = streams.contains { ($0.type ?? "").lowercased() == "audio" }
            let hasRealVideo = streams.contains {
                ($0.type ?? "").lowercased() == "video" && !coverImageCodecs.contains(($0.codec ?? "").lowercased())
            }
            if hasAudio && !hasRealVideo { return true }
        }
        let containers = [mediaSource.container, item.container].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if containers.contains(where: { audioOnlyExtensions.contains($0) }) { return true }
        let paths = [mediaSource.path, mediaSource.directStreamUrl, item.path].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        for path in paths where !path.isEmpty {
            let cleanPath = path.split(separator: "?").first.map(String.init) ?? path
            if audioOnlyExtensions.contains(URL(fileURLWithPath: cleanPath).pathExtension.lowercased()) { return true }
        }
        return false
    }

    static func detectMTVConcertContext(item: EmbyItem, mediaSource: MediaSourceInfo, isAudioOnly: Bool) -> Bool {
        if isAudioOnly || item.id.hasPrefix("mtv-") || mediaSource.id.hasPrefix("mtv-") { return true }
        let itemType = (item.type ?? "").lowercased()
        if itemType == "musicvideo" || itemType == "concert" || itemType == "musicartist" { return true }
        if let genres = item.genres, genres.contains(where: {
            let lower = $0.lowercased()
            return lower.contains("music") || lower.contains("concert") || lower.contains("音乐") || lower.contains("音樂") || lower.contains("演唱会")
        }) { return true }
        let searchable = [item.name, item.seriesName ?? "", mediaSource.path ?? ""].joined(separator: " ").lowercased()
        return concertKeywords.contains(where: { searchable.contains($0) })
    }
}
#endif
