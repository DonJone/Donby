import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC

extension PlayerView {
    /// Builds the current Now Playing metadata snapshot for macOS Control Center, media keys, and AirPods routing.
    func makeNowPlayingMetadata(
        isPlaying: Bool,
        isStopped: Bool = false,
        elapsedOverride: Double? = nil,
        durationOverride: Double? = nil
    ) -> NowPlayingTrackMetadata {
        let elapsed = max(0, elapsedOverride ?? autoHideBox.liveCurrentTime)
        let dur: Double = {
            if let override = durationOverride, override.isFinite, override > 1 { return override }
            if telemetryBox.duration > 1 { return telemetryBox.duration }
            return max(0, currentItem.durationSeconds)
        }()
        let companionOverride = companionBox.companion?.makeNowPlayingTitleOverride()
        let title = companionOverride?.title ?? topBarTitleString
        let subtitle: String? = {
            if let companionSub = companionOverride?.subtitle, !companionSub.isEmpty {
                return companionSub
            }
            if let sName = currentItem.seriesName, !sName.isEmpty {
                return sName
            }
            return nil
        }()
        let activeQueueId = autoHideBox.pendingEpisodeSwitchItemId ?? currentItem.id
        let epIdx = episodesQueue.firstIndex(where: { $0.id == activeQueueId })
        let hasCompanionSetlist = (companionBox.companion?.showsSetlistDrawerTab == true) && (companionOverride != nil)
        let canPrev = hasCompanionSetlist || (epIdx.map { $0 > 0 } ?? false)
        let canNext = hasCompanionSetlist || (epIdx.map { $0 + 1 < episodesQueue.count } ?? false)
        return NowPlayingTrackMetadata(
            title: title,
            subtitle: subtitle,
            durationSeconds: dur,
            elapsedSeconds: elapsed,
            playbackRate: playbackSpeed,
            isPlaying: isPlaying,
            isStopped: isStopped,
            queueIndex: episodesQueue.count > 1 ? epIdx : nil,
            queueCount: episodesQueue.count > 1 ? episodesQueue.count : nil,
            canPreviousTrack: canPrev,
            canNextTrack: canNext
        )
    }

    /// Registers CoreAudio default output monitoring and macOS `MPRemoteCommandCenter` handlers
    /// (Play/Pause, Stop, Previous/Next Episode, and Control Center timeline seek).
    func configureAudioRouteCoordinator() {
        autoHideBox.audioRouteCoordinator.activateSession(
            onDefaultOutputDeviceChanged: { descriptor in
                handleAudioOutputRouteChanged(descriptor: descriptor)
            },
            handlers: NowPlayingCommandHandlers(
                onPlay: {
                    DonbyLogger.shared.log("收到系统媒体键命令: Play", level: .info, subsystem: "Player")
                    guard guardLocalPlaybackControlAllowed() else { return }
                    guard playerHandle != nil, !isPlaying else { return }
                    showControlsAndResetTimer()
                    togglePlayPause()
                },
                onPause: {
                    DonbyLogger.shared.log("收到系统媒体键命令: Pause", level: .info, subsystem: "Player")
                    guard guardLocalPlaybackControlAllowed() else { return }
                    guard playerHandle != nil, isPlaying else { return }
                    showControlsAndResetTimer()
                    togglePlayPause()
                },
                onTogglePlayPause: {
                    DonbyLogger.shared.log("收到系统媒体键命令: TogglePlayPause", level: .info, subsystem: "Player")
                    showControlsAndResetTimer()
                    togglePlayPause()
                },
                onStop: {
                    DonbyLogger.shared.log("收到系统媒体键命令: Stop", level: .info, subsystem: "Player")
                    guard guardLocalPlaybackControlAllowed() else { return }
                    guard playerHandle != nil, isPlaying else { return }
                    showControlsAndResetTimer()
                    togglePlayPause()
                },
                onPreviousTrack: {
                    DonbyLogger.shared.log("收到系统媒体键命令: PreviousTrack (上一曲/上一集)", level: .info, subsystem: "Player")
                    guard guardLocalPlaybackControlAllowed() else { return }
                    showControlsAndResetTimer()
                    if companionBox.companion?.handleRemoteTrackCommand(-1) == true {
                        syncNowPlayingState(isPlaying: isPlaying)
                        return
                    }
                    playAdjacentEpisode(offset: -1)
                },
                onNextTrack: {
                    DonbyLogger.shared.log("收到系统媒体键命令: NextTrack (下一曲/下一集)", level: .info, subsystem: "Player")
                    guard guardLocalPlaybackControlAllowed() else { return }
                    showControlsAndResetTimer()
                    if companionBox.companion?.handleRemoteTrackCommand(+1) == true {
                        syncNowPlayingState(isPlaying: isPlaying)
                        return
                    }
                    playAdjacentEpisode(offset: +1)
                },
                onSeekToPosition: { targetSeconds in
                    guard guardLocalPlaybackControlAllowed(), playerHandle != nil else { return }
                    let dur = telemetryBox.duration > 1 ? telemetryBox.duration : max(0, currentItem.durationSeconds)
                    let clamped = dur > 0 ? min(max(0, targetSeconds), dur) : max(0, targetSeconds)
                    showControlsAndResetTimer()
                    seekTo(clamped)
                }
            )
        )
    }

    func syncNowPlayingState(
        isPlaying: Bool,
        isStopped: Bool = false,
        elapsedOverride: Double? = nil,
        durationOverride: Double? = nil
    ) {
        let meta = makeNowPlayingMetadata(
            isPlaying: isPlaying,
            isStopped: isStopped,
            elapsedOverride: elapsedOverride,
            durationOverride: durationOverride
        )
        autoHideBox.lastPublishedNowPlayingDuration = meta.durationSeconds
        autoHideBox.audioRouteCoordinator.updateNowPlaying(meta)
    }

    /// Publishes duration to `MPNowPlayingInfoCenter` once demuxed duration becomes known (e.g., local files).
    func syncNowPlayingDurationIfNeeded(effectiveDuration: Double, livePos: Double) {
        guard effectiveDuration.isFinite, effectiveDuration > 1 else { return }
        let prev = autoHideBox.lastPublishedNowPlayingDuration
        if prev <= 1 || abs(effectiveDuration - prev) > 1.5 {
            syncNowPlayingState(isPlaying: isPlaying, elapsedOverride: livePos, durationOverride: effectiveDuration)
        }
    }

    func notifyCompanionChaptersUpdated(_ chapters: [PlaybackChapterItem], durationSeconds: Double) {
        let effectiveDur = durationSeconds > 1 ? durationSeconds : telemetryBox.duration
        companionBox.companion?.onChaptersUpdated(chapters, durationSeconds: effectiveDur)
        syncNowPlayingState(isPlaying: isPlaying, durationOverride: effectiveDur > 1 ? effectiveDur : nil)
    }

    func syncCompanionProgressTick(
        nowUptime: TimeInterval,
        livePos: Double,
        effectiveDuration: Double
    ) {
        let prevOverride = companionBox.companion?.makeNowPlayingTitleOverride()
        companionBox.companion?.onProgressTick(
            nowUptime: nowUptime,
            livePos: livePos,
            isPlaying: isPlaying,
            hasRenderedFirstFrame: hasRenderedFirstFrame,
            isOpeningMedia: isOpeningMedia,
            isWaitingForSeekOrBuffer: isWaitingForSeekOrBuffer,
            didHandlePlaybackEnded: didHandlePlaybackEnded,
            playbackSpeed: playbackSpeed
        )
        let nextOverride = companionBox.companion?.makeNowPlayingTitleOverride()
        if prevOverride?.title != nextOverride?.title || prevOverride?.subtitle != nextOverride?.subtitle {
            syncNowPlayingState(isPlaying: isPlaying, elapsedOverride: livePos, durationOverride: effectiveDuration)
        }
    }

    /// Re-asserts Donby as the active Now Playing media client when returning to the player window
    /// after another app (e.g., Chrome/Safari) previously took media key focus.
    func handlePlayerWindowOrAppFocused(window: NSWindow?) {
        if let window, let hostWin = autoHideBox.hostWindow, window !== hostWin { return }
        guard openingErrorMessage == nil else { return }
        if isPlaying {
            syncNowPlayingState(isPlaying: true)
        } else if playerHandle != nil {
            syncNowPlayingState(isPlaying: false)
        }
    }

    /// Lazily hydrates the episode queue in the background (0ms playback startup cost) when an episode
    /// was launched directly from Continue Watching / Watch History / Search without a preloaded queue,
    /// enabling both HUD and macOS F7/F9 Previous/Next Episode controls.
    func hydrateEpisodesQueueIfNeeded() {
        autoHideBox.episodeQueueHydrationTask?.cancel()
        autoHideBox.episodeQueueHydrationTask = nil
        guard currentItem.isEpisode, episodesQueue.count <= 1 else { return }
        let itemSnapshot = currentItem
        let server = resolvedServer
        let useUHD = appState.isUsingUHDExtension(for: server)
        let extPlugin = useUHD ? DonbyAppExtensionCenter.shared.plugin : nil
        let targetSeriesId = itemSnapshot.seriesId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetSeriesName = itemSnapshot.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !targetSeriesId.isEmpty || !targetSeriesName.isEmpty else { return }

        autoHideBox.episodeQueueHydrationTask = Task {
            var fetched: [EmbyItem] = []
            let trimmedHost = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedHost.isEmpty && !server.accessToken.isEmpty && !targetSeriesId.isEmpty {
                if let extPlugin {
                    let stubSeries = EmbyItem(
                        id: targetSeriesId,
                        name: targetSeriesName,
                        serverId: server.id.uuidString,
                        type: "Series",
                        uhdMediaType: "tv"
                    )
                    if let extRes = try? await extPlugin.resolveSeriesStartEpisode(server: server, seriesItem: stubSeries),
                       extRes.episodes.contains(where: { $0.id == itemSnapshot.id }) {
                        fetched = extRes.episodes
                    }
                } else {
                    if let sId = itemSnapshot.seasonId, !sId.isEmpty,
                       let seasonEps = try? await EmbyClient.shared.fetchEpisodes(server: server, seriesId: targetSeriesId, seasonId: sId),
                       seasonEps.contains(where: { $0.id == itemSnapshot.id }) {
                        fetched = seasonEps
                    }
                    if fetched.count <= 1,
                       let allEps = try? await EmbyClient.shared.fetchEpisodes(server: server, seriesId: targetSeriesId),
                       allEps.contains(where: { $0.id == itemSnapshot.id }) {
                        fetched = allEps
                    }
                }
            }
            if fetched.count <= 1 {
                let entries = DonbyDownloadManager.shared.entries
                let offlineEps: [EmbyItem] = await Task.detached(priority: .utility) {
                    let groups = DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: entries)
                    guard let matched = groups.first(where: {
                        (!targetSeriesId.isEmpty && $0.displayItem.id == targetSeriesId)
                        || (!targetSeriesName.isEmpty && $0.displayItem.name == targetSeriesName)
                        || $0.episodesBySeason.values.contains(where: { eps in eps.contains(where: { $0.id == itemSnapshot.id }) })
                    }) else { return [] }
                    return matched.episodesBySeason.keys.sorted().flatMap { seasonKey in
                        (matched.episodesBySeason[seasonKey] ?? []).sorted {
                            ($0.indexNumber ?? 0) < ($1.indexNumber ?? 0)
                        }
                    }
                }.value
                if offlineEps.count > 1 && offlineEps.contains(where: { $0.id == itemSnapshot.id }) {
                    fetched = offlineEps
                }
            }
            guard !Task.isCancelled, fetched.count > 1 else { return }
            await MainActor.run {
                guard episodesQueue.count <= 1,
                      fetched.contains(where: { $0.id == currentItem.id }) else { return }
                episodesQueue = fetched
                syncNowPlayingState(isPlaying: isPlaying)
                DonbyLogger.shared.log(
                    "后台已补全剧集播放队列 (\(fetched.count) 集)，已启用上下集与媒体键切集",
                    level: .info,
                    subsystem: "Player"
                )
            }
        }
    }

    /// Runs `AVAudioRoutingArbiter.begin(.playback)` in parallel with media open so startup latency stays 0ms,
    /// while still rebinding `AudioQueue` if AirPods finish switching back from iPhone during or after open.
    func beginInitialPlaybackRouteArbitration(generation: Int) {
        autoHideBox.pendingRouteRebuildOnOpenGeneration = nil
        autoHideBox.audioRouteCoordinator.beginPlaybackArbitration(isResume: false) { outcome in
            guard self.activePlaybackGeneration == generation else { return }
            if let err = outcome.errorDescription {
                DonbyLogger.shared.log("音频路由仲裁返回异常（继续播放）: \(err)", level: .warning, subsystem: "Player")
            }
            if outcome.defaultDeviceChanged {
                DonbyLogger.shared.log("音频路由仲裁已切换默认输出设备（开播阶段）", level: .info, subsystem: "Player")
                if let handle = self.playerHandle {
                    dk_player_notify_audio_route_change(handle)
                } else {
                    self.autoHideBox.pendingRouteRebuildOnOpenGeneration = generation
                }
            }
        }
    }

    /// Reclaims Bluetooth audio output (e.g., AirPods previously taken by iPhone) before starting `AudioQueue` on resume.
    func resumePlaybackWithAudioRouteArbitration(expectedGeneration: Int, didSeekFromEnded: Bool) {
        syncNowPlayingState(isPlaying: true, elapsedOverride: didSeekFromEnded ? 0 : autoHideBox.liveCurrentTime)
        autoHideBox.audioRouteCoordinator.beginPlaybackArbitration(isResume: true) { outcome in
            guard self.activePlaybackGeneration == expectedGeneration,
                  self.isPlaying,
                  let handle = self.playerHandle else { return }
            if let err = outcome.errorDescription {
                DonbyLogger.shared.log("恢复播放音频路由仲裁异常（继续恢复）: \(err)", level: .warning, subsystem: "Player")
            } else if outcome.timedOut {
                DonbyLogger.shared.log("恢复播放音频路由仲裁超时，先行启动播放并等待设备切换热重载", level: .warning, subsystem: "Player")
            } else if outcome.defaultDeviceChanged {
                DonbyLogger.shared.log("音频路由仲裁已将默认输出切回当前 Mac，重建 AudioQueue", level: .info, subsystem: "Player")
                dk_player_notify_audio_route_change(handle)
            }
            let resumedPos = didSeekFromEnded ? 0 : dk_player_get_position(handle)
            self.autoHideBox.liveCurrentTime = resumedPos
            self.autoHideBox.lastObservedPos = resumedPos
            self.autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
            dk_player_play(handle)
            self.syncNowPlayingState(isPlaying: true)
        }
    }

    func handlePauseAudioRoute(elapsedOverride: Double? = nil) {
        autoHideBox.audioRouteCoordinator.didPause(
            metadata: makeNowPlayingMetadata(isPlaying: false, elapsedOverride: elapsedOverride)
        )
    }

    func handleAudioOutputRouteChanged(descriptor: AudioOutputDeviceDescriptor) {
        DonbyLogger.shared.log(
            "检测到系统默认音频输出切换: \(descriptor.displaySummary)",
            level: .info,
            subsystem: "Player"
        )
        if let handle = playerHandle {
            dk_player_notify_audio_route_change(handle)
        } else if isOpeningMedia {
            autoHideBox.pendingRouteRebuildOnOpenGeneration = activePlaybackGeneration
        }
    }

    func deactivateAudioRouteSession() {
        autoHideBox.pendingRouteRebuildOnOpenGeneration = nil
        autoHideBox.episodeQueueHydrationTask?.cancel()
        autoHideBox.episodeQueueHydrationTask = nil
        autoHideBox.audioRouteCoordinator.deactivateSession()
    }
}
