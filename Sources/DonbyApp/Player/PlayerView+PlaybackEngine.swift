import SwiftUI
import Combine
import AppKit
import ImageIO
import UniformTypeIdentifiers
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

private func dkTurboReadCB(
    _ opaque: UnsafeMutableRawPointer?,
    _ buf: UnsafeMutablePointer<UInt8>?,
    _ size: Int32
) -> Int32 {
    guard let opaque, let buf, size > 0 else { return -1 }
    let handle = Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue()
    return Int32(handle.read(into: buf, count: Int(size)))
}

private func dkTurboSeekCB(
    _ opaque: UnsafeMutableRawPointer?,
    _ offset: Int64,
    _ whence: Int32
) -> Int64 {
    guard let opaque else { return -1 }
    let handle = Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue()
    return handle.seek(offset: offset, whence: whence)
}

private func dkTurboAbortCB(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    let handle = Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue()
    handle.abort()
}

private func dkTurboCloseCB(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    let handle = Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeRetainedValue()
    handle.close()
}

extension PlayerView {
    func handleProgressTimerTick() {
        if isCastingActive { handleCastProgressTimerTick(); return }
        let hudVisible = showControls || activeDrawer != nil
        let needsLegacyMediaInfo = (activeDrawer == .mediaInfo)
        let needsLegacySpeed = isWaitingForSeekOrBuffer || needsLegacyMediaInfo
        if currentResource.isLocalOrOfflineMedia {
            if hudVisible || needsLegacySpeed || isOpeningMedia {
                telemetryBox.updateDownloadSpeed(0.0, syncLegacy: needsLegacySpeed)
            }
        } else if playerHandle == nil && (showControls || isOpeningMedia || needsLegacySpeed) {
            telemetryBox.updateDownloadSpeed(activeTurboHandle?.currentWireSpeedMBs ?? 0.0, syncLegacy: needsLegacySpeed)
        }
            guard let handle = playerHandle, !autoHideBox.isScrubbing else { return }
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let newPos = dk_player_get_position(handle)
            let sinceSeek = nowUptime - lastSeekCommitUptime
            let isSettlingSeek = sinceSeek < 0.75 && abs(newPos - lastSeekCommitTarget) > 0.35
            if !isSettlingSeek {
                autoHideBox.liveCurrentTime = newPos
                if hudVisible {
                    telemetryBox.updateCurrentTime(newPos, syncLegacy: needsLegacyMediaInfo)
                }
            }
            let livePos = autoHideBox.liveCurrentTime
            if isPlaying && hasRenderedFirstFrame && !didHandlePlaybackEnded && !isOpeningMedia {
                if autoHideBox.lastObservedPos < 0 || abs(newPos - autoHideBox.lastObservedPos) > 0.04 {
                    autoHideBox.lastObservedPos = newPos
                    autoHideBox.lastObservedPosUptime = nowUptime
                    if isWaitingForSeekOrBuffer && !isSettlingSeek {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isWaitingForSeekOrBuffer = false
                        }
                    }
                } else if !autoHideBox.audioRouteCoordinator.isArbitratingResume && (nowUptime - autoHideBox.lastObservedPosUptime) >= 0.48 {
                    if !isWaitingForSeekOrBuffer {
                        telemetryBox.syncLegacySnapshot()
                        withAnimation(.easeIn(duration: 0.14)) {
                            isWaitingForSeekOrBuffer = true
                        }
                    }
                }
            } else if isWaitingForSeekOrBuffer {
                isWaitingForSeekOrBuffer = false
            }
            let dur = dk_player_get_duration(handle)
            let effectiveDuration = dur > 0 ? dur : (currentItem.durationSeconds > 0 ? currentItem.durationSeconds : telemetryBox.duration)
            if dur > 0 {
                telemetryBox.updateDuration(dur, syncLegacy: needsLegacyMediaInfo)
            } else if currentItem.durationSeconds > 0 {
                telemetryBox.updateDuration(currentItem.durationSeconds, syncLegacy: needsLegacyMediaInfo)
            }
            syncNowPlayingDurationIfNeeded(effectiveDuration: effectiveDuration, livePos: livePos)
            let newBuffered = dk_player_get_buffered_duration(handle)
            let displayBuffered = resolveEffectiveBufferedAheadSeconds(demuxBuffered: newBuffered, currentTime: livePos, duration: effectiveDuration)
            autoHideBox.liveBufferedAheadSeconds = displayBuffered
            if hudVisible {
                telemetryBox.updateBufferedAhead(displayBuffered, syncLegacy: needsLegacyMediaInfo)
            }
            let needsSuperFrameSanitize = (!superFrameCapable && colorPipelineState.superFrameEngine != .off) || (!aiSuperFrameCapable && colorPipelineState.superFrameEngine == .aiRIFE)
            let needsSRSanitize = (!metalFXCapable && colorPipelineState.superResolutionEngine == .metalFX) || (!anime4KCapable && colorPipelineState.superResolutionEngine == .anime4K)
            let needsColorSanitize = hasRenderedFirstFrame && (needsSuperFrameSanitize || needsSRSanitize || !PlayerColorPipelineState.isDynamicRangeTargetAvailable(
                colorPipelineState.dynamicRange, isDolbyVision: telemetryBox.kernelStats.is_dolby_vision, isHDR: telemetryBox.kernelStats.is_hdr
            ))
            if showControls || needsLegacyMediaInfo || isWaitingForSeekOrBuffer || telemetryBox.kernelStats.width == 0 || needsColorSanitize {
                var freshStats = DKRuntimeStats()
                dk_player_get_stats(handle, &freshStats)
                telemetryBox.updateKernelStats(freshStats, forceUpdate: needsLegacyMediaInfo, syncLegacy: needsLegacyMediaInfo)
                if hasRenderedFirstFrame && freshStats.width > 0 {
                    let sanitized = colorPipelineState.sanitized(
                        isDolbyVision: freshStats.is_dolby_vision, isHDR: freshStats.is_hdr, hasVideoTrack: true,
                        superFrameCapable: superFrameCapable, aiSuperFrameCapable: aiSuperFrameCapable,
                        metalFXCapable: metalFXCapable, anime4KCapable: anime4KCapable
                    )
                    if sanitized != colorPipelineState { colorPipelineState = sanitized }
                }
                let syncSpeedToLegacy = isWaitingForSeekOrBuffer || needsLegacyMediaInfo
                if currentResource.isLocalOrOfflineMedia {
                    telemetryBox.updateDownloadSpeed(0.0, syncLegacy: syncSpeedToLegacy)
                } else if let turboHandle = activeTurboHandle {
                    telemetryBox.updateDownloadSpeed(turboHandle.currentWireSpeedMBs, syncLegacy: syncSpeedToLegacy)
                } else {
                    telemetryBox.updateDownloadSpeed(max(0.0, freshStats.download_speed_mbs), syncLegacy: syncSpeedToLegacy)
                }
            }

            let pState = dk_player_get_state(handle)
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
            if pState == DK_STATE_ENDED && !didHandlePlaybackEnded {
                didHandlePlaybackEnded = true
                isPlaying = false
                autoHideBox.audioRouteCoordinator.didStopOrEnd(
                    clearNowPlaying: false,
                    metadata: makeNowPlayingMetadata(isPlaying: false, isStopped: false, elapsedOverride: livePos)
                )
                telemetryBox.updateCurrentTime(livePos, force: true, syncLegacy: needsLegacyMediaInfo)
                finishedItemPendingCleanup = (currentItem.id, currentResource.mediaSource.id)
                traktNotifyStopped(positionSeconds: livePos, isFinished: true)
                companionBox.companion?.onPlaybackEnded(livePos: livePos, playbackSpeed: playbackSpeed)
                let srv = resolvedServer
                if !isDirectOrLocalPlaybackSession {
                    if let ext = DonbyMediaServiceRegistry.shared.provider(for: srv.type), !srv.accessToken.isEmpty {
                        let itm = currentItem
                        let assetId = currentResource.mediaSource.id
                        let endPos = livePos
                        Task {
                            await ext.reportPlayback(server: srv, kind: .finished, item: itm, assetId: assetId, positionSeconds: endPos)
                        }
                    } else if !srv.host.isEmpty && !srv.accessToken.isEmpty {
                        let itm = currentItem
                        let assetId = currentResource.mediaSource.id
                        let psId = currentResource.playSessionId
                        let endPos = livePos
                        Task {
                            await EmbyClient.shared.reportPlaybackStopped(
                                server: srv,
                                itemId: itm.id,
                                mediaSourceId: assetId,
                                playSessionId: psId,
                                positionSeconds: endPos
                            )
                            try? await EmbyClient.shared.setPlayed(server: srv, itemId: itm.id, played: true)
                        }
                    }
                }
                DonbyDownloadManager.shared.updateOfflinePlaybackProgress(
                    itemId: currentItem.id,
                    played: true,
                    positionSeconds: 0,
                    durationSeconds: telemetryBox.duration,
                    persistDiskNow: true
                )
                if let idx = episodesQueue.firstIndex(where: { $0.id == currentItem.id }),
                   episodesQueue.indices.contains(idx + 1) {
                    let nextEp = episodesQueue[idx + 1]
                    // In an active Watch Party, a non-host guest's natural episode-end must not
                    // silently switch their local player away from the room's media — only the
                    // host (or any member in shared-control mode) may drive auto-advance.
                    let allowsAutoAdvance = (companionBox.companion as? WatchPartyAutoAdvanceGating)?
                        .allowsLocalEpisodeAutoAdvance ?? true
                    if allowsAutoAdvance {
                        appState.showToast(L10n.f("player.toast.autoplay_next", "正在自动连播下一集: %@", String(describing: nextEp.name)), icon: "forward.end.fill")
                        switchToEpisode(nextEp)
                        return
                    }
                }
            } else if pState == DK_STATE_ERROR && openingErrorMessage == nil {
                stopNativeKernel()
                autoHideBox.audioRouteCoordinator.didStopOrEnd(clearNowPlaying: true)
                isPlaying = false
                isOpeningMedia = false
                isWaitingForSeekOrBuffer = false
                openingErrorMessage = L10n.t("player.error.stream_interrupted", "媒体流读取中断或网络连接异常，请检查网络或更换线路")
                DonbyLogger.shared.log("播放内核报告流读取异常中断 (DK_STATE_ERROR)", level: .error, subsystem: "Player")
                return
            }

            // Stall health check & auto-recovery
            let healthEval = autoHideBox.healthPolicy.evaluate(
                now: Date().timeIntervalSinceReferenceDate,
                position: livePos,
                bufferedAhead: newBuffered,
                isPaused: !isPlaying,
                isOpening: isOpeningMedia,
                isEnded: didHandlePlaybackEnded,
                isScrubbing: autoHideBox.isScrubbing,
                seekGeneration: seekGeneration,
                isSeeking: dk_player_is_seeking(handle)
            )
            switch healthEval {
            case .none, .progressed:
                break
            case .recover:
                DonbyLogger.shared.log("触发播放卡顿自动恢复 at \(String(format: "%.1fs", livePos))", level: .warning, subsystem: "PlaybackHealth")
                appState.showToast(L10n.t("player.toast.stall_reconnecting", "缓冲停滞，正在自动重连当前位置..."), icon: "arrow.clockwise")
                startNativeKernelPlayback(startSeconds: livePos, resetHealthPolicy: false)
                return
            case .fail(let reason):
                stopNativeKernel()
                autoHideBox.audioRouteCoordinator.didStopOrEnd(clearNowPlaying: true)
                isPlaying = false
                isOpeningMedia = false
                isWaitingForSeekOrBuffer = false
                openingErrorMessage = L10n.f("player.error.recovery_failed", "媒体流连续恢复失败，请尝试切换线路 (%@)", String(describing: reason))
                DonbyLogger.shared.log("播放健康检查终止: \(reason)", level: .error, subsystem: "PlaybackHealth")
                return
            }

            // Intro / outro chapter + per-season skip detector
            evaluateIntroOutroSkipWindow()
            prefetchNextEpisodeIfNearEnd()

            // Update watch history periodically (every 5s) to avoid UI frame drops
            if abs(livePos - autoHideBox.lastRecordedPosition) >= 5.0 {
                autoHideBox.lastRecordedPosition = livePos
                saveCurrentWatchProgress(isFinal: false)
            }
    }

    func reloadPlaybackWithResolvedServer(at startSeconds: Double, resetHealthPolicy: Bool = true) {
        if currentResource.isLocalOrOfflineMedia {
            startNativeKernelPlayback(startSeconds: startSeconds, resetHealthPolicy: resetHealthPolicy)
            return
        }
        stopNativeKernel()
        let expectedGeneration = activePlaybackGeneration
        isOpeningMedia = true
        hasRenderedFirstFrame = false
        isWaitingForSeekOrBuffer = false
        openingErrorMessage = nil
        let srv = resolvedServer
        let item = currentItem
        let preset = appState.preferredVersionPreset
        let audioIdx = selectedAudioIdx
        let subIdx = selectedSubIdx
        let enable302 = appState.enable302Cache
        let defer302 = appState.turboEnabled
        autoHideBox.lineReloadTask?.cancel()
        autoHideBox.lineReloadTask = Task {
            do {
                let res = try await PlaybackIntentCoordinator.shared.resolveAndCacheResource(
                    server: srv,
                    item: item,
                    preferredPreset: preset,
                    audioStreamIndex: audioIdx,
                    subtitleStreamIndex: subIdx,
                    enable302Cache: enable302,
                    defer302ProbeWhenTurbo: defer302
                )
                guard !Task.isCancelled, self.activePlaybackGeneration == expectedGeneration else { return }
                self.autoHideBox.lineReloadTask = nil
                self.currentResource = res
                self.resetStartupFallbackContext(for: res)
                self.startNativeKernelPlayback(startSeconds: startSeconds, resetHealthPolicy: resetHealthPolicy)
            } catch {
                guard !Task.isCancelled, self.activePlaybackGeneration == expectedGeneration else { return }
                self.autoHideBox.lineReloadTask = nil
                self.isOpeningMedia = false
                self.openingErrorMessage = L10n.f("player.error.reresolve_failed", "重新解析播放地址失败: %@", error.localizedDescription)
            }
        }
    }

    func startNativeKernelPlayback(startSeconds: Double, allowWarmCacheRetry: Bool = true, resetHealthPolicy: Bool = true) {
        stopNativeKernel()
        activePlaybackGeneration &+= 1
        let thisGeneration = activePlaybackGeneration
        beginInitialPlaybackRouteArbitration(generation: thisGeneration)
        syncNowPlayingState(isPlaying: true, elapsedOverride: max(0, startSeconds))
        isOpeningMedia = true
        hasRenderedFirstFrame = false
        isWaitingForSeekOrBuffer = false
        autoHideBox.lastObservedPos = -1.0
        autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
        autoHideBox.liveCurrentTime = max(0, startSeconds)
        autoHideBox.liveBufferedAheadSeconds = 0
        openingErrorMessage = nil
        didHandlePlaybackEnded = false
        finishedItemPendingCleanup = nil
        telemetryBox.updateCurrentTime(max(0, startSeconds), force: true, syncLegacy: true)
        telemetryBox.updateDuration(1, syncLegacy: true)
        telemetryBox.updateBufferedAhead(0, syncLegacy: true)
        telemetryBox.updateDownloadSpeed(0.0, syncLegacy: true)
        telemetryBox.updateKernelStats(DKRuntimeStats(), forceUpdate: true, syncLegacy: true)
        localExternalSubtitleName = nil
        secondaryLocalSubtitleName = nil
        activeSubtitleSelection = .off
        activeSecondarySubtitleSelection = .off
        kernelAudioTracks = []
        kernelSubtitleTracks = []
        activeAudioAVIndex = nil
        if appState.subtitleStyle.primaryDelaySeconds != 0 || appState.subtitleStyle.secondaryDelaySeconds != 0 {
            appState.subtitleStyle.primaryDelaySeconds = 0
            appState.subtitleStyle.secondaryDelaySeconds = 0
        }
        kernelChapters = []
        skipBannerLabel = nil
        didAutoSkipIntroForCurrentItem = false
        didAutoSkipOutroForCurrentItem = false
        prefetchedNextEpisodeResource = nil
        prefetchedNextEpisodeInFlightId = nil
        seekGeneration += 1
        if resetHealthPolicy {
            autoHideBox.healthPolicy.reset()
        }

        let urlStr: String = {
            if currentResource.streamURL.isFileURL || currentResource.streamURL.scheme == "file" {
                return currentResource.streamURL.path
            }
            if let unescaped = currentResource.streamURL.absoluteString.removingPercentEncoding, unescaped.hasPrefix("file://") {
                return String(unescaped.dropFirst("file://".count))
            }
            return currentResource.streamURL.absoluteString
        }()
        let headersStr = currentResource.headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        let hwDecode = appState.enableHardwareDecode
        let cachePoolMB = Int32(appState.cachePoolSizeMB)
        let speed = playbackSpeed
        let vol = volume
        let muted = isMuted
        let audioIdx = selectedAudioIdx
        let subIdx = selectedSubIdx
        let isExplicitSubOff = explicitSubtitleOff
        let (preAudioHint, preSubHint, preExternalSub) = computePreOpenTrackHints(
            audioIdx: audioIdx,
            subIdx: subIdx,
            isExplicitSubOff: isExplicitSubOff
        )
        let reqHeadersForSub = currentResource.headers
        let openBox = OpeningPlayerBox()
        self.openingBox = openBox

        // Stop any background detail-page preload immediately so active playback owns full bandwidth
        // and inherits all already-preloaded chunks from the shared TieredAssetChunkStore.
        DonbyTurboCacheEngine.shared.cancelDetailPreload()

        let turboSetup = prepareTurboPlaybackHandle(urlStr: urlStr, startSeconds: startSeconds)
        let preparedTurboHandle = turboSetup.handle
        let preparedTurboStore = turboSetup.store
        let hadWarmCachedHeader = turboSetup.hadWarmCachedHeader
        self.activeTurboHandle = preparedTurboHandle
        if currentResource.isLocalOrOfflineMedia {
            telemetryBox.previewEngine.configure(localPath: urlStr)
        } else if let preparedTurboStore {
            telemetryBox.previewEngine.configure(chunkStore: preparedTurboStore, turboHandle: preparedTurboHandle)
        } else {
            telemetryBox.previewEngine.reset()
        }

        let srv = resolvedServer
        let serverCapDesc = appState.serverCapabilities[srv.id].map { String($0.activeVideoDeliveryLimit) } ?? "none"
        let budgetDesc = preparedTurboHandle != nil ? "\(appState.effectiveConnectionBudget(for: srv)) (serverCap=\(serverCapDesc))" : "n/a"
        let attemptMeta = prepareStartupAttemptMetadata(
            urlStr: urlStr,
            isFreshOpenCycle: allowWarmCacheRetry,
            usedTurbo: preparedTurboHandle != nil,
            budgetDesc: budgetDesc
        )
        DonbyLogger.shared.log(attemptMeta.openLogMessage, level: .info, subsystem: "Player")

        let (styleSnap, initialAnchor) = (appState.subtitleStyle, resolvedDualAnchorMode()) // MainActor snapshot: no hops before open
        Task.detached(priority: .userInitiated) {
            let prefetchedExtSubTask: Task<(url: URL, text: String, isAss: Bool)?, Never>? = preExternalSub.map { extItem in
                Task.detached(priority: .utility) {
                    var req = URLRequest(url: extItem.url, timeoutInterval: 15)
                    for (k, v) in reqHeadersForSub { req.setValue(v, forHTTPHeaderField: k) }
                    let urlExt = extItem.url.pathExtension.lowercased()
                    let ext = urlExt.isEmpty ? (extItem.codec ?? "").lowercased() : urlExt
                    guard let (data, _) = try? await URLSession.shared.data(for: req),
                          let decoded = SubtitleTextDecoder.decode(data: data, fileExtension: ext) else {
                        return nil
                    }
                    let isAss = (ext == "ass" || ext == "ssa" || decoded.text.contains("[Script Info]"))
                    return (extItem.url, decoded.text, isAss)
                }
            }

            let handle = dk_player_create()
            guard let handle else {
                prefetchedExtSubTask?.cancel()
                preparedTurboHandle?.close()
                await MainActor.run {
                    if self.openingBox === openBox { self.openingBox = nil }
                    guard self.activePlaybackGeneration == thisGeneration else { return }
                    self.activeTurboHandle = nil
                    self.releasePlaybackNetworkPriority()
                    self.openingErrorMessage = L10n.t("player.error.kernel_init_failed", "初始化原生播放内核失败")
                    self.isOpeningMedia = false
                }
                return
            }
            guard openBox.setHandle(handle) else {
                prefetchedExtSubTask?.cancel()
                preparedTurboHandle?.close()
                dk_player_destroy(handle)
                return
            }
            var initialSubCfg = Self.makeKernelSubtitleStyleConfig(styleSnap, anchorMode: initialAnchor)
            dk_player_set_subtitle_style(handle, &initialSubCfg)
            dk_player_set_buffer_limit_mb(handle, cachePoolMB)
            if let turboHandle = preparedTurboHandle {
                let handleAddr = UInt(bitPattern: handle)
                turboHandle.setShouldYieldReadHandler {
                    guard let ptr = OpaquePointer(bitPattern: handleAddr) else { return true }
                    return dk_player_should_yield_read(ptr)
                }
                let opaque = Unmanaged.passRetained(turboHandle).toOpaque()
                dk_player_set_custom_io(handle, opaque, dkTurboReadCB, dkTurboSeekCB, dkTurboAbortCB, dkTurboCloseCB)
                if let rawBridge = turboHandle.rawBridge {
                    dk_player_attach_stream_bridge(handle, rawBridge)
                }
            }
            let openStartUptime = ProcessInfo.processInfo.systemUptime
            let ret = dk_player_open_with_tracks(handle, urlStr, headersStr, startSeconds, hwDecode, preAudioHint, preSubHint)
            let openElapsedMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - openStartUptime) * 1000.0).rounded()))
            let chunk0Status = (ret != 0) ? (preparedTurboHandle?.lastChunk0FailureStatusCode ?? 0) : 0
            let turboErr = (ret != 0) ? preparedTurboHandle?.lastChunk0ErrorSummary : nil
            let kernelErr = (ret != 0) ? Self.copyKernelLastOpenError(handle: handle) : nil
            if ret == 0 {
                preparedTurboHandle?.markInitialOpenCompleted()
            } else {
                prefetchedExtSubTask?.cancel()
            }
            openBox.clear()
            let addr = UInt(bitPattern: handle)

            await MainActor.run {
                if self.openingBox === openBox { self.openingBox = nil }
                guard let validHandle = OpaquePointer(bitPattern: addr) else { return }
                guard self.activePlaybackGeneration == thisGeneration, !openBox.isAborted else {
                    Task.detached(priority: .userInitiated) {
                        dk_player_close(validHandle)
                        dk_player_destroy(validHandle)
                    }
                    return
                }
                if ret != 0 {
                    self.handleStartupOpenFailure(
                        validHandle: validHandle,
                        urlStr: urlStr,
                        startSeconds: startSeconds,
                        allowWarmCacheRetry: allowWarmCacheRetry,
                        hadWarmCachedHeader: hadWarmCachedHeader,
                        resetHealthPolicy: resetHealthPolicy,
                        attemptIndex: attemptMeta.attemptIndex,
                        totalAttempts: attemptMeta.totalAttempts,
                        preparedTurboHandle: preparedTurboHandle,
                        preparedTurboStore: preparedTurboStore,
                        kernelReturnCode: ret,
                        elapsedMs: openElapsedMs,
                        chunk0Status: chunk0Status,
                        turboErrorSummary: turboErr,
                        kernelErrorSummary: kernelErr
                    )
                    return
                }

                self.playerHandle = validHandle
                if self.autoHideBox.pendingRouteRebuildOnOpenGeneration == thisGeneration {
                    self.autoHideBox.pendingRouteRebuildOnOpenGeneration = nil
                    dk_player_notify_audio_route_change(validHandle)
                }
                self.isOpeningMedia = false

                dk_player_set_rate(validHandle, speed); self.playbackSpeed = dk_player_get_rate(validHandle); self.telemetryBox.playbackRate = Double(self.playbackSpeed)
                dk_player_set_volume(validHandle, vol, muted)
                self.applyKernelSubtitleStyle()

                let discovered = Self.queryKernelTracks(handle: validHandle)
                self.kernelAudioTracks = discovered.audio
                self.kernelSubtitleTracks = discovered.subtitles
                self.kernelChapters = Self.queryKernelChapters(handle: validHandle)

                // Resolve initial audio track (mapping Emby MediaStream.index -> FFmpeg AVStream index via ordinal)
                let audioOpts = self.cachedAudioOptions
                if let requestedEmbyAudio = audioIdx,
                   let matchedAudio = audioOpts.first(where: { $0.embyIndex == requestedEmbyAudio })
                       ?? audioOpts.first(where: { $0.avStreamIndex == requestedEmbyAudio }) {
                    self.activeAudioAVIndex = matchedAudio.avStreamIndex
                    if discovered.selectedAudioIndex != matchedAudio.avStreamIndex {
                        dk_player_select_track(validHandle, 1, Int32(matchedAudio.avStreamIndex))
                    }
                } else if let autoAudio = discovered.selectedAudioIndex {
                    self.activeAudioAVIndex = autoAudio
                }

                // Resolve initial subtitle track: explicit override -> scoped item/series memory -> smart default (bilingual/Chinese) -> global preference fallback -> smart default fallback -> kernel auto
                let subOpts = self.cachedSubtitleOptions
                let candidates = subOpts.map(\.trackCandidate)
                let origin = self.resolvedMediaOriginContext()
                let defaultPlan = SubtitleTrackMatcher.defaultSelectionPlan(in: candidates, origin: origin)
                let planHasChineseOrBilingual: Bool = {
                    guard let planPriIdx = defaultPlan.primaryIndex, candidates.indices.contains(planPriIdx) else { return false }
                    let c = candidates[planPriIdx]
                    return defaultPlan.primaryIsBilingual || SubtitleLanguageBucket.detect(language: c.language, title: c.title).isChinese
                }()
                let applySmartOrAutoFallback = {
                    if let planPriIdx = defaultPlan.primaryIndex {
                        self.applySubtitleOptionOnStartup(subOpts[planPriIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                    } else if let autoSub = discovered.selectedSubIndex {
                        self.activeSubtitleSelection = .embedded(avStreamIndex: autoSub)
                    } else {
                        self.activeSubtitleSelection = .off
                    }
                }
                if isExplicitSubOff {
                    self.activeSubtitleSelection = .off
                    if discovered.selectedSubIndex != nil {
                        dk_player_select_track(validHandle, 2, -1)
                    }
                } else if let requestedEmbySub = subIdx, requestedEmbySub >= 0 {
                    if let matchedOpt = subOpts.first(where: { $0.embyIndex == requestedEmbySub })
                        ?? subOpts.first(where: {
                            if case .embedded(let avIdx) = $0.selection { return avIdx == requestedEmbySub }
                            return false
                        }) {
                        self.applySubtitleOptionOnStartup(matchedOpt, handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                    } else {
                        applySmartOrAutoFallback()
                    }
                } else if let remembered = self.appState.resolvedScopedPrimarySubtitleMemory(serverId: self.resolvedServer.id, item: self.currentItem) {
                    if remembered.isDisabled {
                        self.activeSubtitleSelection = .off
                        if discovered.selectedSubIndex != nil {
                            dk_player_select_track(validHandle, 2, -1)
                        }
                    } else if let localPath = remembered.localFilePath,
                              FileManager.default.fileExists(atPath: localPath) {
                        self.loadLocalExternalSubtitleURL(
                            URL(fileURLWithPath: localPath),
                            asSecondary: false,
                            silentToast: true,
                            persist: false
                        )
                    } else if let matchedIdx = SubtitleTrackMatcher.bestMatchIndex(in: candidates, for: remembered) {
                        self.applySubtitleOptionOnStartup(subOpts[matchedIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                    } else if planHasChineseOrBilingual, let planPriIdx = defaultPlan.primaryIndex {
                        self.applySubtitleOptionOnStartup(subOpts[planPriIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                    } else if let globalPref = self.appState.resolvedGlobalPrimarySubtitleFallback(),
                              let matchedIdx = SubtitleTrackMatcher.bestMatchIndex(in: candidates, for: globalPref) {
                        self.applySubtitleOptionOnStartup(subOpts[matchedIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                    } else {
                        applySmartOrAutoFallback()
                    }
                } else if planHasChineseOrBilingual, let planPriIdx = defaultPlan.primaryIndex {
                    self.applySubtitleOptionOnStartup(subOpts[planPriIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                } else if let globalPref = self.appState.resolvedGlobalPrimarySubtitleFallback(),
                          let matchedIdx = SubtitleTrackMatcher.bestMatchIndex(in: candidates, for: globalPref) {
                    self.applySubtitleOptionOnStartup(subOpts[matchedIdx], handle: validHandle, defaultSelectedAV: discovered.selectedSubIndex, generation: thisGeneration, prefetchedExternalTask: prefetchedExtSubTask)
                } else {
                    applySmartOrAutoFallback()
                }

                // Resolve secondary subtitle: explicit item/series memory first, else auto-synthesize bilingual pair
                if isExplicitSubOff || self.activeSubtitleSelection == .off {
                    self.activeSecondarySubtitleSelection = .off
                } else if let scopedSecondary = self.appState.resolvedScopedSecondarySubtitleMemory(serverId: self.resolvedServer.id, item: self.currentItem) {
                    if scopedSecondary.isDisabled {
                        self.activeSecondarySubtitleSelection = .off
                    } else if let localPath = scopedSecondary.localFilePath,
                              FileManager.default.fileExists(atPath: localPath) {
                        self.loadLocalExternalSubtitleURL(
                            URL(fileURLWithPath: localPath),
                            asSecondary: true,
                            silentToast: true,
                            persist: false
                        )
                    } else if let secIdx = SubtitleTrackMatcher.bestMatchIndex(in: candidates, for: scopedSecondary),
                              subOpts[secIdx].selection != self.activeSubtitleSelection {
                        let secOpt = subOpts[secIdx]
                        switch secOpt.selection {
                        case .embedded(let avIdx):
                            self.secondaryLocalSubtitleName = nil
                            self.activeSecondarySubtitleSelection = .embedded(avStreamIndex: avIdx)
                            dk_player_select_secondary_subtitle_track(validHandle, Int32(avIdx))
                        case .remoteExternal:
                            if let ext = secOpt.externalItem {
                                self.loadRemoteExternalSubtitle(item: ext, embyStreamIndex: secOpt.embyIndex, silentToast: true, asSecondary: true)
                            }
                        case .off, .localExternal:
                            self.activeSecondarySubtitleSelection = .off
                        }
                    } else {
                        self.activeSecondarySubtitleSelection = .off
                    }
                } else if let priIdx = subOpts.firstIndex(where: { $0.selection == self.activeSubtitleSelection }) {
                    let priOpt = subOpts[priIdx]
                    let priIsBilingual = SubtitleTrackMatcher.isBilingualTrack(language: priOpt.language, title: priOpt.label)
                    if priIsBilingual || origin.isChineseOriginal {
                        self.activeSecondarySubtitleSelection = .off
                    } else if let secIdx = SubtitleTrackMatcher.defaultSecondaryIndex(
                        in: candidates,
                        primaryIndex: priIdx,
                        origin: origin
                    ), subOpts[secIdx].selection != self.activeSubtitleSelection {
                        let secOpt = subOpts[secIdx]
                        switch secOpt.selection {
                        case .embedded(let avIdx):
                            self.secondaryLocalSubtitleName = nil
                            self.activeSecondarySubtitleSelection = .embedded(avStreamIndex: avIdx)
                            dk_player_select_secondary_subtitle_track(validHandle, Int32(avIdx))
                        case .remoteExternal:
                            if let ext = secOpt.externalItem {
                                self.loadRemoteExternalSubtitle(item: ext, embyStreamIndex: secOpt.embyIndex, silentToast: true, asSecondary: true)
                            }
                        case .off, .localExternal:
                            self.activeSecondarySubtitleSelection = .off
                        }
                    } else {
                        self.activeSecondarySubtitleSelection = .off
                    }
                } else {
                    self.activeSecondarySubtitleSelection = .off
                }
                self.applyKernelSubtitleStyle()
                self.isPlaying = true
                self.syncNowPlayingState(isPlaying: true, elapsedOverride: max(0, startSeconds), durationOverride: dk_player_get_duration(validHandle))
                let priDesc = subOpts.first(where: { $0.selection == self.activeSubtitleSelection })?.label ?? "关闭"
                let secDesc = subOpts.first(where: { $0.selection == self.activeSecondarySubtitleSelection })?.label ?? "关闭"
                DonbyLogger.shared.log("原生播放器配置就绪，画面启动渲染 (章节: \(self.kernelChapters.count), 字幕: 主=\(priDesc) | 副=\(secDesc))", level: .info, subsystem: "Player")
            }
        }

        traktNotifyStarted(positionSeconds: startSeconds)
        guard !isDirectOrLocalPlaybackSession, !srv.host.isEmpty, !srv.accessToken.isEmpty else { return }
        let itm = currentItem
        let msId = currentResource.mediaSource.id
        let psId = currentResource.playSessionId
        Task {
            if let ext = DonbyMediaServiceRegistry.shared.provider(for: srv.type) {
                await ext.reportPlayback(server: srv, kind: .progress, item: itm, assetId: msId, positionSeconds: startSeconds)
            } else {
                await EmbyClient.shared.reportPlaybackStart(
                    server: srv,
                    itemId: itm.id,
                    mediaSourceId: msId,
                    playSessionId: psId,
                    positionSeconds: startSeconds
                )
            }
        }
    }

    func releasePlaybackNetworkPriority() {
        if let token = playbackNetworkPriorityToken {
            playbackNetworkPriorityToken = nil
            DonbyDownloadManager.shared.endPlaybackNetworkPriority(token: token)
        }
    }

    func stopNativeKernel() {
        activePlaybackGeneration &+= 1
        autoHideBox.lineReloadTask?.cancel()
        autoHideBox.lineReloadTask = nil
        autoHideBox.coalescedSeekTask?.cancel()
        autoHideBox.coalescedSeekTask = nil
        autoHideBox.pendingCoalescedSeekTarget = nil
        let activeHandle = playerHandle
        self.playerHandle = nil
        if let activeHandle { dk_player_request_abort(activeHandle) }
        openingBox?.abort()
        openingBox = nil
        let turboToClose = activeTurboHandle
        self.activeTurboHandle = nil
        turboToClose?.abort()
        releasePlaybackNetworkPriority()
        episodeSwitchTask?.cancel()
        episodeSwitchTask = nil
        telemetryBox.previewEngine.reset()
        telemetryBox.updateDownloadSpeed(0.0, syncLegacy: true)
        telemetryBox.updateBufferedAhead(0, syncLegacy: true)
        skipBannerLabel = nil
        isAutoAligningSubtitle = false
        lastAutoAlignSummary = nil
        lastSubtitleAlignUndo = nil
        secondarySubtitleTimeScale = 1.0
        isSecondaryAlignedToPrimary = false
        guard activeHandle != nil || turboToClose != nil else { return }
        Task.detached(priority: .userInitiated) {
            if let handle = activeHandle {
                dk_player_close(handle)
                dk_player_destroy(handle)
            }
            // Close off MainActor in case flushMeta / store locks contend with disk I/O
            turboToClose?.close()
        }
    }

    func guardLocalPlaybackControlAllowed() -> Bool {
        if !WatchPartySessionManager.shared.shouldAllowLocalPlaybackControl {
            WatchPartySessionManager.shared.showTransientToast(L10n.t("watchparty.toast.host_only_locked", "当前房间仅房主可控制播放"))
            return false
        }
        return true
    }

    func togglePlayPause() {
        guard guardLocalPlaybackControlAllowed() else { return }
        if isCastingActive { handleCastTogglePlayPause(); return }
        guard playerHandle != nil else { return }
        let wasEnded = dk_player_get_state(playerHandle!) == DK_STATE_ENDED
        applyRemotePlayPause(paused: isPlaying)
        traktNotifyPlayPauseChanged(isPlaying: isPlaying)
        if wasEnded {
            // Ended-replay restarts from 0 — make sure the room/companion follows the restart, not just the pause state.
            companionBox.companion?.onLocalSeek(seconds: 0, isPlaying: isPlaying, playbackSpeed: playbackSpeed)
        }
        companionBox.companion?.onLocalPlayPauseChanged(
            isPlaying: isPlaying,
            livePos: autoHideBox.liveCurrentTime,
            playbackSpeed: playbackSpeed
        )
    }

    func seekRelative(_ delta: Double) {
        guard guardLocalPlaybackControlAllowed() else { return }
        let base = autoHideBox.pendingCoalescedSeekTarget ?? autoHideBox.liveCurrentTime
        let target = max(0, min(telemetryBox.duration, base + delta))
        if autoHideBox.coalescedSeekTask == nil { seekTo(target) } else { // leading edge: dispatch at 0ms
            autoHideBox.pendingCoalescedSeekTarget = target
            lastSeekCommitUptime = ProcessInfo.processInfo.systemUptime
            lastSeekCommitTarget = target
            autoHideBox.liveCurrentTime = target
            telemetryBox.updateCurrentTime(target, force: true, syncLegacy: activeDrawer == .mediaInfo)
        }
        autoHideBox.coalescedSeekTask?.cancel()
        autoHideBox.coalescedSeekTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard !Task.isCancelled else { return }
            autoHideBox.coalescedSeekTask = nil
            guard let finalTarget = autoHideBox.pendingCoalescedSeekTarget else { return }
            seekTo(finalTarget)
        }
    }

    func seekTo(_ seconds: Double, accurate: Bool = false) {
        guard guardLocalPlaybackControlAllowed() else { return }
        if isCastingActive { handleCastSeek(to: seconds); return }
        applyRemoteSeek(to: seconds, accurate: accurate)
        companionBox.companion?.onLocalSeek(seconds: seconds, isPlaying: isPlaying, playbackSpeed: playbackSpeed)
    }

    static func queryKernelChapters(handle: OpaquePointer) -> [PlaybackChapterItem] {
        let count = dk_player_get_chapter_count(handle)
        guard count > 0 else { return [] }
        var chapters: [PlaybackChapterItem] = []
        chapters.reserveCapacity(Int(count))
        for ord in 0..<count {
            var info = DKChapterInfo()
            if dk_player_get_chapter_info(handle, ord, &info) {
                chapters.append(PlaybackChapterItem(id: Int(info.index), startSeconds: info.start_sec, endSeconds: info.end_sec, title: cString(from: info.title)))
            }
        }
        return chapters
    }

    static func cString<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            var length = 0
            while length < raw.count && base[length] != 0 { length += 1 }
            return String(decoding: raw.prefix(length), as: UTF8.self)
        }
    }
}
