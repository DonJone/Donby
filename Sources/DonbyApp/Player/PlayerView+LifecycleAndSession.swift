import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

extension PlayerView {
    var isDirectOrLocalPlaybackSession: Bool {
        currentResource.isLocalOrOfflineMedia
            || currentResource.localOriginFileURL != nil
            || currentResource.playSessionId.hasPrefix("direct-")
    }

    /// Eligible for Trakt scrobble: remote Emby/Jellyfin/UHDNow streams plus offline downloads with Emby metadata.
    var isTraktEligibleSession: Bool {
        if currentResource.playSessionId.hasPrefix("offline-") {
            return true
        }
        return !isDirectOrLocalPlaybackSession
    }

    func traktScrobbleDurationSeconds() -> Double {
        let dur = telemetryBox.duration
        if dur > 0 { return dur }
        return currentItem.durationSeconds
    }

    func traktNotifyStarted(positionSeconds: Double) {
        autoHideBox.didSendTraktStopForCurrentItem = false
        TraktSyncManager.shared.handlePlaybackStarted(
            item: currentItem,
            positionSeconds: positionSeconds,
            durationSeconds: traktScrobbleDurationSeconds(),
            isEligible: isTraktEligibleSession
        )
    }

    func traktNotifyPlayPauseChanged(isPlaying: Bool) {
        let pos = autoHideBox.liveCurrentTime
        let dur = traktScrobbleDurationSeconds()
        if isPlaying {
            TraktSyncManager.shared.handlePlaybackResumed(
                item: currentItem,
                positionSeconds: pos,
                durationSeconds: dur,
                isEligible: isTraktEligibleSession
            )
        } else {
            TraktSyncManager.shared.handlePlaybackPaused(
                item: currentItem,
                positionSeconds: pos,
                durationSeconds: dur,
                isEligible: isTraktEligibleSession
            )
        }
    }

    func traktNotifyStopped(item: EmbyItem? = nil, positionSeconds: Double? = nil, isFinished: Bool = false) {
        guard !autoHideBox.didSendTraktStopForCurrentItem else { return }
        autoHideBox.didSendTraktStopForCurrentItem = true
        let targetItem = item ?? currentItem
        let pos = positionSeconds ?? autoHideBox.liveCurrentTime
        let dur = telemetryBox.duration > 0 ? telemetryBox.duration : targetItem.durationSeconds
        TraktSyncManager.shared.handlePlaybackStopped(
            item: targetItem,
            positionSeconds: pos,
            durationSeconds: dur,
            isFinished: isFinished,
            isEligible: isTraktEligibleSession
        )
    }

    func handleEmbySyncTimerTick() {
        guard !isOpeningMedia, openingErrorMessage == nil, playerHandle != nil, !didHandlePlaybackEnded else { return }
        guard !isDirectOrLocalPlaybackSession else { return }
        let srv = resolvedServer
        guard !srv.host.isEmpty && !srv.accessToken.isEmpty else { return }
        let livePos = autoHideBox.liveCurrentTime
        let itm = currentItem
        let assetId = currentResource.mediaSource.id
        let playSessionId = currentResource.playSessionId
        let paused = !isPlaying
        if let ext = DonbyMediaServiceRegistry.shared.provider(for: srv.type) {
            Task {
                await ext.reportPlayback(server: srv, kind: .progress, item: itm, assetId: assetId, positionSeconds: livePos)
            }
        } else {
            Task {
                await EmbyClient.shared.reportPlaybackProgress(
                    server: srv,
                    itemId: itm.id,
                    mediaSourceId: assetId,
                    playSessionId: playSessionId,
                    positionSeconds: livePos,
                    isPaused: paused
                )
            }
        }
    }

    func prefetchNextEpisodeIfNearEnd() {
        let livePos = autoHideBox.liveCurrentTime
        let dur = telemetryBox.duration
        guard dur > 90, livePos >= max(dur * 0.72, dur - 120) else { return }
        guard let idx = episodesQueue.firstIndex(where: { $0.id == currentItem.id }),
              episodesQueue.indices.contains(idx + 1) else {
            return
        }
        let nextEp = episodesQueue[idx + 1]
        let server = resolvedServer
        if DonbyDownloadManager.shared.completedEntry(for: nextEp.id, serverId: server.id) != nil {
            return
        }
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // If control-plane resource is already resolved, opportunistically micro-stage Head + Cues + Intro-Skip landing
        // once current playback buffer has >= 12s cushion so episode handoff starts in <150ms.
        if let ready = prefetchedNextEpisodeResource, ready.itemId == nextEp.id {
            guard appState.turboEnabled,
                  autoHideBox.liveBufferedAheadSeconds >= 12.0,
                  !isWaitingForSeekOrBuffer else { return }
            let res = ready.resource
            let urlLower = res.streamURL.absoluteString.lowercased()
            guard (urlLower.hasPrefix("http://") || urlLower.hasPrefix("https://")),
                  !urlLower.contains(".m3u8"),
                  !urlLower.contains(".mpd") else { return }
            let nextAssetKey = DonbyTurboCacheEngine.makeAssetKey(
                serverId: server.id,
                itemId: nextEp.id,
                mediaSourceId: res.mediaSource.id
            )
            let memoryCap = max(64, appState.turboMemoryCacheMB) * 1024 * 1024
            let nextStore = DonbyTurboCacheEngine.shared.store(for: nextAssetKey, maxMemoryBytes: memoryCap, persistDisk: true)
            guard !nextStore.hasChunk(0) else { return }

            let nextPref = appState.effectiveSkipPreference(serverId: server.id, item: nextEp)
            let nextStartSec: Double = {
                if nextEp.resumePositionSeconds > 0.5 { return nextEp.resumePositionSeconds }
                if nextPref.introEnabled && nextPref.mode == .automatic && nextPref.introSeconds > 5 {
                    return nextPref.introSeconds
                }
                return 0.0
            }()
            let redirectKey = EmbyClient.redirectCacheKey(
                serverId: server.id,
                itemId: nextEp.id,
                mediaSourceId: res.mediaSource.id,
                baseURL: server.activeBaseURL
            )
            let originURL = res.originStreamURL ?? res.streamURL
            let cachedRedirect: URL? = (res.originStreamURL != nil && res.originStreamURL != res.streamURL)
                ? res.streamURL
                : NetworkRouteWarmStore.shared.cachedRedirect(for: redirectKey)
            let nextDuration = Double(nextEp.runTimeTicks ?? res.mediaSource.runTimeTicks ?? 0) / 10_000_000.0
            let shouldSave302 = appState.enable302Cache && server.cache302Request

            DonbyTurboCacheEngine.shared.startMicroStagePreload(
                assetKey: nextAssetKey,
                streamURL: originURL,
                cachedRedirectURL: cachedRedirect,
                headers: res.headers,
                knownTotalSize: res.mediaSource.size,
                durationSeconds: nextDuration,
                startPositionSeconds: nextStartSec,
                maxMemoryBytes: memoryCap,
                onResolvedRedirectURL: shouldSave302 ? Self.makeRedirectStoreHandler(key: redirectKey) : nil
            )
            return
        }

        if prefetchedNextEpisodeInFlightId == nextEp.id {
            return
        }
        let preset = appState.preferredVersionPreset
        let audioIdx = selectedAudioIdx
        let enable302 = appState.enable302Cache
        let defer302 = appState.turboEnabled
        prefetchedNextEpisodeInFlightId = nextEp.id

        Task {
            let resolved = try? await PlaybackIntentCoordinator.shared.resolveAndCacheResource(
                server: server,
                item: nextEp,
                preferredPreset: preset,
                audioStreamIndex: audioIdx,
                subtitleStreamIndex: nil,
                enable302Cache: enable302,
                defer302ProbeWhenTurbo: defer302
            )
            await MainActor.run {
                if self.prefetchedNextEpisodeInFlightId == nextEp.id {
                    self.prefetchedNextEpisodeInFlightId = nil
                }
                if let resolved {
                    self.prefetchedNextEpisodeResource = (itemId: nextEp.id, resource: resolved)
                }
            }
        }
    }

    func evaluateIntroOutroSkipWindow() {
        let dur = telemetryBox.duration
        guard dur > 60 else {
            skipBannerLabel = nil
            return
        }
        let pref = appState.effectiveSkipPreference(serverId: resolvedServer.id, item: currentItem)
        let chapterIntroEnd = pref.chapterDetection
            ? ChapterSkipDetector.detectIntroEndSeconds(chapters: kernelChapters, duration: dur)
            : nil
        let chapterOutroStart = pref.chapterDetection
            ? ChapterSkipDetector.detectOutroStartSeconds(chapters: kernelChapters, duration: dur)
            : nil

        let introEnd: Double? = {
            guard pref.introEnabled else { return nil }
            if pref.hasUserMarkedIntro { return pref.introSeconds > 5 ? pref.introSeconds : nil }
            if let ch = chapterIntroEnd { return ch }
            return pref.introSeconds > 5 ? pref.introSeconds : nil
        }()

        let outroStart: Double? = {
            guard pref.outroEnabled else { return nil }
            if pref.hasUserMarkedOutro && pref.outroSeconds > 5 { return max(60, dur - pref.outroSeconds) }
            if let ch = chapterOutroStart { return ch }
            return pref.outroSeconds > 5 ? max(60, dur - pref.outroSeconds) : nil
        }()

        let hasNextEp: Bool = {
            if let idx = episodesQueue.firstIndex(where: { $0.id == currentItem.id }) {
                return episodesQueue.indices.contains(idx + 1)
            }
            return false
        }()

        let livePos = autoHideBox.liveCurrentTime
        if let introEnd, livePos >= 1.5, livePos < introEnd - 1.5 {
            if pref.mode == .automatic && !didAutoSkipIntroForCurrentItem && currentItemStartPositionSeconds < introEnd {
                didAutoSkipIntroForCurrentItem = true
                seekTo(introEnd)
                appState.showToast(L10n.f("player.toast.intro_skipped", "已自动跳过片头 (%@)", String(describing: formatTime(introEnd))), icon: "forward.fill")
                skipBannerLabel = nil
                return
            }
            if skipBannerIsOutro || skipBannerLabel != L10n.t("player.skip.intro", "跳过片头") {
                skipBannerLabel = L10n.t("player.skip.intro", "跳过片头")
                skipBannerTargetSec = introEnd
                skipBannerIsOutro = false
            }
            return
        }

        if let outroStart, livePos >= outroStart, livePos < dur - 2.0, hasNextEp {
            if pref.mode == .automatic && appState.autoNextEpisode && !didAutoSkipOutroForCurrentItem {
                didAutoSkipOutroForCurrentItem = true
                if let idx = episodesQueue.firstIndex(where: { $0.id == currentItem.id }),
                   episodesQueue.indices.contains(idx + 1) {
                    let nextEp = episodesQueue[idx + 1]
                    appState.showToast(L10n.f("player.toast.outro_autoplay_next", "片尾自动连播下一集: %@", String(describing: nextEp.name)), icon: "forward.end.fill")
                    switchToEpisode(nextEp)
                }
                skipBannerLabel = nil
                return
            }
            if !skipBannerIsOutro || skipBannerLabel != L10n.t("player.skip.outro_next", "跳过片尾 · 下一集") {
                skipBannerLabel = L10n.t("player.skip.outro_next", "跳过片尾 · 下一集")
                skipBannerTargetSec = dur
                skipBannerIsOutro = true
            }
            return
        }

        if skipBannerLabel != nil {
            skipBannerLabel = nil
        }
    }

    private static let diagnosticsDateFormatter = ISO8601DateFormatter()

    func exportRedactedDiagnostics() {
        let appVer = DonbyAppInfo.version
        let stats = telemetryBox.kernelStats
        var lines: [String] = []
        lines.append("Donby Diagnostics Report (v\(appVer))")
        lines.append("Time: \(Self.diagnosticsDateFormatter.string(from: Date()))")
        let srv = resolvedServer
        lines.append("Server Type: \(srv.type.rawValue) | Line: \(srv.activeLineName)")
        lines.append("Item: \(currentItem.name) | Route: \(currentResource.routeNote)")
        lines.append("Stream URL: \(currentResource.streamURL.absoluteString)")
        lines.append("Decoder: \(stats.is_hw_accelerated ? "VideoToolbox HW" : "Software") | \(stats.width)x\(stats.height) @ \(String(format: "%.3f", stats.fps))fps")
        lines.append("HDR: DoVi=\(stats.is_dolby_vision) HDR=\(stats.is_hdr) | Codec: \(Self.cString(from: stats.video_codec)) / \(Self.cString(from: stats.audio_codec))")
        lines.append("Position: \(String(format: "%.2f", autoHideBox.liveCurrentTime)) / \(String(format: "%.2f", telemetryBox.duration)) | BufferedAhead: \(String(format: "%.2f", autoHideBox.liveBufferedAheadSeconds))s | Turbo: \(activeTurboHandle != nil)")
        lines.append("Recent Logs:")
        let allLogs = DonbyLogger.shared.exportAllText().components(separatedBy: .newlines).suffix(80)
        lines.append(contentsOf: allLogs)

        let redacted = PlaybackDiagnosticsRedactor.redact(lines.joined(separator: "\n"))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(redacted, forType: .string)
        appState.showToast(L10n.t("player.toast.diagnostics_copied", "已复制脱敏诊断报告到剪贴板"), icon: "checkmark.shield.fill")
    }

    func playAdjacentEpisode(offset: Int) {
        let baseId = autoHideBox.pendingEpisodeSwitchItemId ?? currentItem.id
        guard let idx = episodesQueue.firstIndex(where: { $0.id == baseId }) else { return }
        let targetIdx = idx + offset
        guard episodesQueue.indices.contains(targetIdx) else {
            appState.showToast(offset > 0 ? L10n.t("player.toast.already_last_episode", "已经是最后一集") : L10n.t("player.toast.already_first_episode", "已经是第一集"), icon: "info.circle")
            return
        }
        let targetEp = episodesQueue[targetIdx]
        autoHideBox.pendingEpisodeSwitchItemId = targetEp.id
        switchToEpisode(targetEp)
    }

    private func isCurrentPlaybackConsideredFinished() -> Bool {
        if didHandlePlaybackEnded || didAutoSkipOutroForCurrentItem { return true }
        if let pending = finishedItemPendingCleanup, pending.itemId == currentItem.id { return true }
        let dur = telemetryBox.duration
        let pos = autoHideBox.liveCurrentTime
        return dur > 60 && pos > 0 && (pos / dur) >= 0.92
    }

    func switchToEpisode(_ nextEp: EmbyItem) {
        episodeSwitchTask?.cancel()
        autoHideBox.pendingEpisodeSwitchItemId = nextEp.id
        let server = resolvedServer
        let preset = appState.preferredVersionPreset
        let audioIdx = selectedAudioIdx
        let enable302 = appState.enable302Cache
        let prevItem = currentItem
        let prevSourceId = currentResource.mediaSource.id
        let prevSessionId = currentResource.playSessionId
        let prevPos = autoHideBox.liveCurrentTime
        let prevWasFinished = isCurrentPlaybackConsideredFinished()
        finishedItemPendingCleanup = nil
        saveCurrentWatchProgress(isFinal: true)

        func commitEpisodeSwitch(with res: ResolvedPlaybackResource) {
            traktNotifyStopped(item: prevItem, positionSeconds: prevPos, isFinished: prevWasFinished)
            if !server.host.isEmpty && !server.accessToken.isEmpty {
                Task {
                    if let ext = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
                        await ext.reportPlayback(server: server, kind: .stopped, item: prevItem, assetId: prevSourceId, positionSeconds: prevPos)
                    } else {
                        await EmbyClient.shared.reportPlaybackStopped(
                            server: server,
                            itemId: prevItem.id,
                            mediaSourceId: prevSourceId,
                            playSessionId: prevSessionId,
                            positionSeconds: prevPos
                        )
                    }
                }
            }
            episodeSwitchTask = nil
            autoHideBox.pendingEpisodeSwitchItemId = nil
            explicitSubtitleOff = false
            selectedSubIdx = nil
            let switchingWhileCasting = isCastingActive
            let castRequestID = switchingWhileCasting ? beginPendingCastProgress(for: nextEp.id) : nil
            currentItem = nextEp
            currentResource = res
            resetStartupFallbackContext(for: res)
            currentItemStartPositionSeconds = nextEp.resumePositionSeconds
            if switchingWhileCasting {
                autoHideBox.liveCurrentTime = nextEp.resumePositionSeconds
                autoHideBox.lastRecordedPosition = nextEp.resumePositionSeconds
                telemetryBox.updateDuration(resolveOwnDurationSeconds(item: nextEp, resource: res), syncLegacy: false)
            } else {
                resetCastProgressToLocal()
            }
            appState.updateDetailFocusedEpisodeIfActive(forItem: nextEp)
            companionBox.companion?.onLocalEpisodeSwitched(
                assetId: res.mediaSource.id,
                positionSeconds: nextEp.resumePositionSeconds,
                playbackSpeed: playbackSpeed
            )
            if switchingWhileCasting {
                castCurrentEpisodeIfActive(startSeconds: nextEp.resumePositionSeconds, requestID: castRequestID)
            } else {
                startNativeKernelPlayback(startSeconds: nextEp.resumePositionSeconds)
            }
            if prevWasFinished {
                appState.cleanupAutoArchivedEntryIfFinished(itemId: prevItem.id, mediaSourceId: prevSourceId)
            }
        }

        // Synchronous 0ms fast-cut when next episode is already prefetched, offline, or in PlaybackIntentCoordinator
        if let cachedNext = prefetchedNextEpisodeResource, cachedNext.itemId == nextEp.id {
            let upgraded = PlaybackIntentCoordinator.shared.cachedResolvedResource(
                server: server,
                itemId: nextEp.id,
                preferredSourceId: cachedNext.resource.mediaSource.id,
                preferredPreset: preset,
                enable302Cache: enable302 && server.cache302Request
            ) ?? cachedNext.resource
            commitEpisodeSwitch(with: upgraded)
            return
        }
        if let offlineEntry = DonbyDownloadManager.shared.completedEntry(
            for: nextEp.id,
            serverId: server.id
        ) ?? DonbyDownloadManager.shared.completedEntry(for: nextEp.id),
           let offlineRes = DonbyDownloadManager.shared.offlinePlayableResource(for: offlineEntry) {
            commitEpisodeSwitch(with: offlineRes)
            return
        }
        if let fastRes = PlaybackIntentCoordinator.shared.cachedResolvedResource(
            server: server,
            itemId: nextEp.id,
            preferredPreset: preset,
            enable302Cache: enable302 && server.cache302Request
        ), fastRes.isDirectStream {
            commitEpisodeSwitch(with: fastRes)
            return
        }

        episodeSwitchTask = Task {
            do {
                let res = try await PlaybackIntentCoordinator.shared.resolveAndCacheResource(
                    server: server,
                    item: nextEp,
                    preferredPreset: preset,
                    audioStreamIndex: audioIdx,
                    subtitleStreamIndex: nil,
                    enable302Cache: enable302,
                    defer302ProbeWhenTurbo: appState.turboEnabled
                )
                guard !Task.isCancelled else { return }
                commitEpisodeSwitch(with: res)
            } catch {
                guard !Task.isCancelled else { return }
                episodeSwitchTask = nil
                autoHideBox.pendingEpisodeSwitchItemId = nil
                syncDisplaySleepInhibition()
                appState.showToast(L10n.f("player.toast.switch_episode_failed", "切换剧集失败: %@", error.localizedDescription), icon: "exclamationmark.triangle.fill", isError: true)
            }
        }
    }

    func captureCurrentFrameScreenshot() {
        guard let metalView = DKMetalLayerView.activeInstance,
              let input = metalView.currentFrameSnapshotInput() else {
            appState.showToast(L10n.t("player.screenshot.not_ready", "当前画面尚未就绪，无法截图"), icon: "camera", isError: true)
            return
        }
        let colorOverride = metalView.colorOverride
        let rawTitle = topBarTitleString
        let sanitizedTitle = rawTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitizedTitle.isEmpty ? "Donby" : String(sanitizedTitle.prefix(64))
        let timeLabel = formatTime(autoHideBox.liveCurrentTime).replacingOccurrences(of: ":", with: "-")

        Task.detached(priority: .userInitiated) {
            guard let cgImg = DKMetalLayerView.renderOffscreenCGImage(
                pixelBuffer: input.pixelBuffer,
                colorUniforms: input.colorUniforms,
                edrHeadroom: input.edrHeadroom,
                colorOverride: colorOverride,
                maxDimension: 3840
            ) else {
                await MainActor.run {
                    appState.showToast(L10n.t("player.screenshot.render_failed", "截图渲染失败"), icon: "camera", isError: true)
                }
                return
            }

            let rep = NSBitmapImageRep(cgImage: cgImg)
            guard let pngData = rep.representation(using: .png, properties: [:]) else {
                await MainActor.run {
                    appState.showToast(L10n.t("player.screenshot.encode_failed", "截图编码失败"), icon: "camera", isError: true)
                }
                return
            }

            let picturesDir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
            let screenshotsDir = picturesDir.appendingPathComponent("Donby", isDirectory: true)
            try? FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)

            let stamp = Int(Date().timeIntervalSince1970)
            let fileURL = screenshotsDir.appendingPathComponent("\(baseName)_\(timeLabel)_\(stamp).png")
            let saved = (try? pngData.write(to: fileURL, options: .atomic)) != nil

            let nsImage = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImage])
                if saved {
                    appState.showToast(L10n.t("player.screenshot.saved_and_copied", "已截图并保存到图片/Donby（已复制）"), icon: "camera.fill")
                } else {
                    appState.showToast(L10n.t("player.screenshot.copied", "已截图并复制到剪贴板"), icon: "camera.fill")
                }
            }
        }
    }

    func toggleFullScreen() { (autoHideBox.hostWindow ?? NSApp.keyWindow)?.toggleFullScreen(nil) }

    func exitPlayer() {
        syncDisplaySleepInhibition(forceDisable: true)
        PlayerWindowController.shared.onWindowCloseRequested = nil
        autoHideBox.autoHideTask?.cancel()
        autoHideBox.lineReloadTask?.cancel()
        autoHideBox.lineReloadTask = nil
        autoHideBox.coalescedSeekTask?.cancel()
        autoHideBox.coalescedSeekTask = nil
        autoHideBox.pendingEpisodeSwitchItemId = nil
        if let mm = mouseMonitor { NSEvent.removeMonitor(mm); mouseMonitor = nil }
        if let km = keyMonitor { NSEvent.removeMonitor(km); keyMonitor = nil }

        let exitingItemId = currentItem.id
        let exitingSourceId = currentResource.mediaSource.id
        let wasOpenedSuccessfully = (!isOpeningMedia && openingErrorMessage == nil && playerHandle != nil)
        let exitingWasFinished = wasOpenedSuccessfully && isCurrentPlaybackConsideredFinished()
        finishedItemPendingCleanup = nil

        if wasOpenedSuccessfully {
            saveCurrentWatchProgress(isFinal: true)
            traktNotifyStopped(isFinished: exitingWasFinished)

            let srv = resolvedServer
            if !isDirectOrLocalPlaybackSession && !srv.host.isEmpty && !srv.accessToken.isEmpty {
                let itm = currentItem
                let msId = currentResource.mediaSource.id
                let psId = currentResource.playSessionId
                let pos = autoHideBox.liveCurrentTime
                Task {
                    if let ext = DonbyMediaServiceRegistry.shared.provider(for: srv.type) {
                        await ext.reportPlayback(server: srv, kind: .stopped, item: itm, assetId: msId, positionSeconds: pos)
                    } else {
                        await EmbyClient.shared.reportPlaybackStopped(
                            server: srv,
                            itemId: itm.id,
                            mediaSourceId: msId,
                            playSessionId: psId,
                            positionSeconds: pos
                        )
                    }
                }
            }
        }

        appState.updateDetailFocusedEpisodeIfActive(forItem: currentItem)
        if WatchPartySessionManager.shared.isInRoom, WatchPartySessionManager.shared.activeSnapshot?.isHost == true, isPlaying {
            companionBox.companion?.onLocalPlayPauseChanged(isPlaying: false, livePos: autoHideBox.liveCurrentTime, playbackSpeed: playbackSpeed)
        }
        companionBox.companion?.onPlayerClose()
        if isCastingActive { stopCastingWithoutResume() }
        castController.stopDiscovery()
        deactivateAudioRouteSession()
        stopNativeKernel()
        if exitingWasFinished {
            appState.cleanupAutoArchivedEntryIfFinished(itemId: exitingItemId, mediaSourceId: exitingSourceId)
        }
        DonbyTurboCacheEngine.shared.scheduleDiskBudgetSweep(minIntervalSeconds: 5.0)
        appState.activePlayback = nil
    }

    // MARK: - Optional UHD Watch Party & Danmu Extension Hooks

    @ViewBuilder
    var watchPartyDrawerContent: some View {
        if let companion = companionBox.companion {
            companion.makeDrawerContent(accentTint: drawerSelectedAccentTint())
        }
    }

    /// Drives the kernel + local state only — never fires companionBox.onLocal* (used for remote-applied actions via the companion driver, and internally by togglePlayPause).
    func applyRemotePlayPause(paused: Bool) {
        guard let handle = playerHandle else { return }
        if paused {
            let exactPos = dk_player_get_position(handle)
            dk_player_pause(handle)
            autoHideBox.liveCurrentTime = exactPos
            autoHideBox.lastObservedPos = exactPos
            autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
            isPlaying = false
            handlePauseAudioRoute(elapsedOverride: exactPos)
            saveCurrentWatchProgress(isFinal: false)
            appState.flushWatchHistory()
        } else {
            let wasEnded = dk_player_get_state(handle) == DK_STATE_ENDED
            if wasEnded {
                didHandlePlaybackEnded = false
                finishedItemPendingCleanup = nil
                autoHideBox.liveCurrentTime = 0
                autoHideBox.lastObservedPos = 0
                autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
                isWaitingForSeekOrBuffer = false
                telemetryBox.updateCurrentTime(0, force: true, syncLegacy: activeDrawer == .mediaInfo)
                dk_player_seek(handle, 0, true)
            } else {
                let exactPos = dk_player_get_position(handle)
                autoHideBox.liveCurrentTime = exactPos
                autoHideBox.lastObservedPos = exactPos
                autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
                isWaitingForSeekOrBuffer = false
            }
            isPlaying = true
            resumePlaybackWithAudioRouteArbitration(
                expectedGeneration: activePlaybackGeneration,
                didSeekFromEnded: wasEnded
            )
        }
        syncDisplaySleepInhibition()
    }

    /// Drives the kernel + local state only — never fires companionBox.onLocal* (used for remote-applied seeks via the companion driver).
    func applyRemoteSeek(to seconds: Double, accurate: Bool = false) {
        autoHideBox.coalescedSeekTask?.cancel()
        autoHideBox.coalescedSeekTask = nil
        autoHideBox.pendingCoalescedSeekTarget = nil
        didHandlePlaybackEnded = false
        seekGeneration += 1
        lastSeekCommitUptime = ProcessInfo.processInfo.systemUptime
        lastSeekCommitTarget = seconds
        autoHideBox.lastObservedPos = seconds
        autoHideBox.lastObservedPosUptime = lastSeekCommitUptime
        autoHideBox.liveCurrentTime = seconds
        telemetryBox.updateCurrentTime(seconds, force: true, syncLegacy: activeDrawer == .mediaInfo)
        if let handle = playerHandle {
            let curPos = dk_player_get_position(handle) // uncached seek: show buffering now, not after 0.48s stall
            if isPlaying, !currentResource.isLocalOrOfflineMedia, seconds < curPos - 0.5 || seconds > curPos + autoHideBox.liveBufferedAheadSeconds { isWaitingForSeekOrBuffer = true }
            dk_player_seek(handle, seconds, accurate)
            activeTurboHandle?.wakeWaitingReads()
        }
        syncNowPlayingState(isPlaying: isPlaying, elapsedOverride: seconds)
    }

    /// Drives the kernel rate only — never fires companionBox.onLocal* (used for remote-applied rate changes via the companion driver).
    func applyRemoteRate(_ rate: Double) {
        if let handle = playerHandle {
            dk_player_set_rate(handle, Float(rate))
            playbackSpeed = dk_player_get_rate(handle)
        } else if rate.isFinite {
            playbackSpeed = Float(min(max(rate, 0.5), 2.0))
        }
        telemetryBox.playbackRate = Double(playbackSpeed)
        syncNowPlayingState(isPlaying: isPlaying)
    }

    func configureAndBindCompanionIfNeeded() {
        companionBox.configureIfNeeded(server: resolvedServer, appState: appState)
        guard let companion = companionBox.companion else { return }
        companion.bindDriver(
            pauseAndGetPosition: {
                guard let handle = playerHandle else { return autoHideBox.liveCurrentTime }
                dk_player_pause(handle)
                isPlaying = false
                syncDisplaySleepInhibition()
                let exactPos = dk_player_get_position(handle)
                handlePauseAudioRoute(elapsedOverride: exactPos)
                autoHideBox.liveCurrentTime = exactPos
                telemetryBox.updateCurrentTime(exactPos, force: true, syncLegacy: activeDrawer == .mediaInfo)
                return exactPos
            },
            play: {
                applyRemotePlayPause(paused: false)
            },
            pause: {
                applyRemotePlayPause(paused: true)
            },
            seekAccurate: { sec in
                applyRemoteSeek(to: sec, accurate: true)
            },
            setRate: { rate in
                applyRemoteRate(Double(rate))
            },
            switchMedia: { item, res, startSec in
                currentItem = item
                currentResource = res
                resetStartupFallbackContext(for: res)
                currentItemStartPositionSeconds = startSec
                startNativeKernelPlayback(startSeconds: startSec)
            },
            snapshot: {
                DonbyPlayerStateSnapshot(
                    isPlaying: isPlaying,
                    hasRenderedFirstFrame: hasRenderedFirstFrame,
                    isOpeningMedia: isOpeningMedia,
                    playbackSpeed: playbackSpeed,
                    liveCurrentTime: autoHideBox.liveCurrentTime,
                    currentMediaSourceId: currentResource.mediaSource.id
                )
            }
        )
        companion.onAppear()
    }

    func saveCurrentWatchProgress(isFinal: Bool = false) {
        guard canPersistCurrentWatchProgress else { return }
        let livePos = autoHideBox.liveCurrentTime
        let dur = telemetryBox.duration
        guard dur > 0 || livePos > 0 else { return }

        let localOriginURL = currentResource.localOriginFileURL
        let streamScheme = currentResource.streamURL.scheme?.lowercased() ?? ""
        let isLocal = localOriginURL != nil ||
                      currentResource.streamURL.isFileURL ||
                      streamScheme == "file" ||
                      (streamScheme.isEmpty && currentResource.streamURL.path.hasPrefix("/"))
        let effectiveLocalPath = localOriginURL?.path ?? currentResource.streamURL.path
        let srv = resolvedServer
        let isEmby = !isLocal && !currentResource.playSessionId.hasPrefix("direct-") && !srv.host.isEmpty && srv.host != "127.0.0.1" && srv.host != "local"

        // Capture stop frame / current video snapshot for local files
        if isLocal {
            let thumbKey = "local_frame_\(effectiveLocalPath)"
            let shouldCapture = isFinal || ArtworkImageCache.shared.imageFromMemory(for: thumbKey) == nil
            if shouldCapture, let metalView = DKMetalLayerView.activeInstance,
               let input = metalView.currentFrameSnapshotInput() {
                let colorOverride = metalView.colorOverride
                Task.detached(priority: .utility) {
                    if let cgImg = DKMetalLayerView.renderOffscreenCGImage(
                        pixelBuffer: input.pixelBuffer,
                        colorUniforms: input.colorUniforms,
                        edrHeadroom: input.edrHeadroom,
                        colorOverride: colorOverride,
                        maxDimension: 480
                    ) {
                        let snapshot = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                        ArtworkImageCache.shared.store(
                            snapshot,
                            for: thumbKey,
                            aliases: ["record_thumb_local:\(effectiveLocalPath)_", "local:\(effectiveLocalPath)"]
                        )
                    }
                }
            }
        }

        let recTitle: String
        let recSubtitle: String?

        if isLocal {
            let parsed = MediaTitleParser.parse(rawName: effectiveLocalPath.components(separatedBy: "/").last ?? currentItem.name)
            recTitle = parsed.mainTitle
            recSubtitle = parsed.subTitle
        } else {
            let meta = appState.formattedWatchRecordMetadata(for: currentItem)
            recTitle = meta.title
            recSubtitle = meta.subtitle
        }

        let resolvedSourceType = isLocal ? "本地文件" : (isEmby ? "Emby" : "网络直链")
        let streamStr = isLocal ? effectiveLocalPath : currentResource.streamURL.absoluteString
        let embyId = isLocal ? nil : (isEmby ? currentItem.id : nil)

        appState.recordWatch(
            title: recTitle,
            subtitle: recSubtitle,
            posterKey: isLocal ? "local_frame_\(streamStr)" : nil,
            posterURL: isEmby ? EmbyClient.shared.imageURL(server: srv, item: currentItem, kind: .primary, maxWidth: 320)?.absoluteString : nil,
            position: livePos,
            duration: dur > 0 ? dur : 3600,
            sourceType: resolvedSourceType,
            streamURLString: streamStr,
            embyItemId: embyId,
            resolutionTag: isLocal ? (telemetryBox.kernelStats.is_hw_accelerated ? "本地 4K" : "本地文件") : (telemetryBox.kernelStats.is_hw_accelerated ? "HW 4K" : "4K UHD"),
            mediaType: isEmby ? currentItem.type : nil,
            seriesId: isEmby ? currentItem.seriesId : nil,
            serverId: (isEmby && !srv.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? srv.id : nil
        )

        DonbyDownloadManager.shared.updateOfflinePlaybackProgress(
            itemId: currentItem.id,
            played: nil,
            positionSeconds: livePos,
            durationSeconds: dur,
            persistDiskNow: isFinal
        )

        if isFinal {
            appState.flushWatchHistory()
        }
    }

    func formatTime(_ sec: Double) -> String {
        guard sec.isFinite && sec >= 0 else { return "00:00" }
        let total = Int(sec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}
