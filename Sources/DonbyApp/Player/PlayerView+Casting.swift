import SwiftUI
import Foundation
import DonbyCore
import DonbyNetwork
import DonbyKernelC

extension PlayerView {
    var isCastingActive: Bool {
        castController.isCastingActive
    }

    var topBarCastButtonView: some View {
        PlayerTopCastButton(
            castController: castController,
            accentTint: drawerSelectedAccentTint(),
            onSelectDevice: { device in startCastingToDevice(device) },
            onSwitchDeliveryMode: { mode in switchCastDeliveryMode(mode) },
            onStopCasting: { stopCastingAndResumeLocally() },
            onInteraction: { showControlsAndResetTimer() }
        )
    }

    @ViewBuilder
    var castingStageOverlayView: some View {
        PlayerCastingStageOverlayView(
            castController: castController,
            accentTint: drawerSelectedAccentTint(),
            onSwitchDeliveryMode: { mode in switchCastDeliveryMode(mode) },
            onResumeLocally: { stopCastingAndResumeLocally() },
            onStopCasting: { stopCastingWithoutResume() }
        )
    }

    func handleCastTogglePlayPause() {
        let nextPlaying = !isPlaying
        isPlaying = nextPlaying
        castController.setPaused(!nextPlaying)
    }

    func handleCastSeek(to seconds: Double) {
        let clamped = max(0, seconds)
        autoHideBox.liveCurrentTime = clamped
        telemetryBox.updateCurrentTime(clamped, force: true, syncLegacy: activeDrawer == .mediaInfo)
        castController.seek(to: clamped)
    }

    func handleCastVolumeSync(overrideVolume: Float? = nil) {
        let target = isMuted ? 0.0 : (overrideVolume ?? volume)
        castController.setVolume(target)
    }

    func startCastingToDevice(_ device: CastDevice) {
        let startSec = max(0, autoHideBox.liveCurrentTime)
        let descriptor = buildCastMediaDescriptor(startSeconds: startSec)
        let selectedSubtitle = activeSubtitleSelection
        let selectedEmbySub = selectedSubIdx
        let localSubName = localExternalSubtitleName
        let resourceSnapshot = currentResource

        // Release local decoder, Metal surface, and playback network priority before opening the
        // cast Turbo stream handle so TieredAssetChunkStore stays warm without competing readers.
        stopNativeKernel()
        autoHideBox.audioRouteCoordinator.didStopOrEnd(clearNowPlaying: true)

        let source = prepareCastMediaSource(startSeconds: startSec)

        isOpeningMedia = false
        openingErrorMessage = nil
        isWaitingForSeekOrBuffer = true
        didHandlePlaybackEnded = false
        isPlaying = true
        autoHideBox.liveCurrentTime = startSec
        autoHideBox.lastRecordedPosition = startSec
        if descriptor.durationSeconds > 1 {
            telemetryBox.updateDuration(descriptor.durationSeconds, syncLegacy: false)
        }
        telemetryBox.updateCurrentTime(startSec, force: true, syncLegacy: false)

        wireCastPlaybackEndedCallback(expectedItemId: descriptor.itemId)

        let mode = castController.deliveryMode
        let controller = castController
        Task { @MainActor in
            let subtitleAsset = await Self.loadCastSubtitleAsset(
                selection: selectedSubtitle,
                selectedEmbyIndex: selectedEmbySub,
                localSubtitleName: localSubName,
                resource: resourceSnapshot
            )
            await controller.startCasting(
                device: device,
                media: descriptor,
                source: source,
                subtitle: subtitleAsset,
                deliveryMode: mode
            )
        }
    }

    func switchCastDeliveryMode(_ mode: CastDeliveryMode) {
        guard castController.isCastingActive else {
            castController.deliveryMode = mode
            return
        }
        let remotePos = castController.remoteStatus.positionSeconds
        let currentPos = max(0, remotePos > 0.5 ? remotePos : autoHideBox.liveCurrentTime)
        let descriptor = buildCastMediaDescriptor(startSeconds: currentPos)
        let source = prepareCastMediaSource(startSeconds: currentPos)
        let selectedSubtitle = activeSubtitleSelection
        let selectedEmbySub = selectedSubIdx
        let localSubName = localExternalSubtitleName
        let resourceSnapshot = currentResource
        let controller = castController

        isWaitingForSeekOrBuffer = true
        Task { @MainActor in
            let subtitleAsset = await Self.loadCastSubtitleAsset(
                selection: selectedSubtitle,
                selectedEmbyIndex: selectedEmbySub,
                localSubtitleName: localSubName,
                resource: resourceSnapshot
            )
            await controller.switchDeliveryMode(
                mode,
                media: descriptor,
                source: source,
                subtitle: subtitleAsset
            )
        }
    }

    func stopCastingAndResumeLocally() {
        saveCurrentWatchProgress(isFinal: false)
        let fallbackPos = max(0, autoHideBox.liveCurrentTime)
        let controller = castController
        controller.onPlaybackEnded = nil

        Task { @MainActor in
            let stoppedPos = await controller.stopCasting()
            let resumePos = stoppedPos > 0.5 ? stoppedPos : fallbackPos
            autoHideBox.liveCurrentTime = resumePos
            autoHideBox.lastRecordedPosition = resumePos
            telemetryBox.updateCurrentTime(resumePos, force: true, syncLegacy: false)
            startNativeKernelPlayback(startSeconds: resumePos)
        }
    }

    func stopCastingWithoutResume() {
        saveCurrentWatchProgress(isFinal: true)
        let controller = castController
        controller.onPlaybackEnded = nil

        Task { @MainActor in
            _ = await controller.stopCasting()
            isPlaying = false
            isWaitingForSeekOrBuffer = false
        }
    }

    func handleCastProgressTimerTick() {
        let status = castController.remoteStatus
        let hudVisible = showControls || activeDrawer != nil
        let needsLegacyMediaInfo = (activeDrawer == .mediaInfo)

        if !autoHideBox.isScrubbing && status.positionSeconds.isFinite && status.positionSeconds >= 0 {
            if status.positionSeconds > 0.05 || autoHideBox.liveCurrentTime <= 0.1 {
                autoHideBox.liveCurrentTime = status.positionSeconds
                if hudVisible {
                    telemetryBox.updateCurrentTime(status.positionSeconds, syncLegacy: needsLegacyMediaInfo)
                }
            }
        }

        let effectiveDuration: Double = {
            if status.durationSeconds.isFinite && status.durationSeconds > 1.0 {
                return status.durationSeconds
            }
            if currentItem.durationSeconds > 1.0 {
                return currentItem.durationSeconds
            }
            return telemetryBox.duration
        }()
        if effectiveDuration > 0 {
            telemetryBox.updateDuration(effectiveDuration, syncLegacy: needsLegacyMediaInfo)
        }

        let speed = max(0.0, castController.activeWireSpeedMBs)
        telemetryBox.updateDownloadSpeed(speed, syncLegacy: isWaitingForSeekOrBuffer || needsLegacyMediaInfo)

        let remoteBuffering: Bool
        let remotePlaying: Bool
        switch castController.phase {
        case .connecting, .buffering:
            remoteBuffering = true
            remotePlaying = true
        case .playing:
            remoteBuffering = status.isBuffering
            remotePlaying = true
        case .paused:
            remoteBuffering = false
            remotePlaying = false
        case .idle, .stopped, .failed:
            remoteBuffering = false
            remotePlaying = status.isPlaying
        }

        if isWaitingForSeekOrBuffer != remoteBuffering {
            isWaitingForSeekOrBuffer = remoteBuffering
        }
        if isPlaying != remotePlaying {
            isPlaying = remotePlaying
        }

        let livePos = autoHideBox.liveCurrentTime
        if livePos > 0 && abs(livePos - autoHideBox.lastRecordedPosition) >= 5.0 {
            autoHideBox.lastRecordedPosition = livePos
            saveCurrentWatchProgress(isFinal: false)
        }
    }

    func castCurrentEpisodeIfActive(startSeconds: Double) {
        guard castController.isCastingActive,
              let activeDevice = castController.activeDevice else {
            return
        }

        let startSec = max(0, startSeconds)
        stopNativeKernel()

        let descriptor = buildCastMediaDescriptor(startSeconds: startSec)
        let source = prepareCastMediaSource(startSeconds: startSec)
        let selectedSubtitle = activeSubtitleSelection
        let selectedEmbySub = selectedSubIdx
        let localSubName = localExternalSubtitleName
        let resourceSnapshot = currentResource

        isOpeningMedia = false
        openingErrorMessage = nil
        isWaitingForSeekOrBuffer = true
        didHandlePlaybackEnded = false
        isPlaying = true
        autoHideBox.liveCurrentTime = startSec
        autoHideBox.lastRecordedPosition = startSec
        if descriptor.durationSeconds > 1 {
            telemetryBox.updateDuration(descriptor.durationSeconds, syncLegacy: false)
        }
        telemetryBox.updateCurrentTime(startSec, force: true, syncLegacy: false)

        wireCastPlaybackEndedCallback(expectedItemId: descriptor.itemId)

        let mode = castController.deliveryMode
        let controller = castController
        Task { @MainActor in
            let subtitleAsset = await Self.loadCastSubtitleAsset(
                selection: selectedSubtitle,
                selectedEmbyIndex: selectedEmbySub,
                localSubtitleName: localSubName,
                resource: resourceSnapshot
            )
            await controller.startCasting(
                device: activeDevice,
                media: descriptor,
                source: source,
                subtitle: subtitleAsset,
                deliveryMode: mode
            )
        }
    }

    // MARK: - Cast Descriptor, Source, and Subtitle Helpers

    func buildCastMediaDescriptor(startSeconds: Double) -> CastMediaDescriptor {
        let meta = appState.formattedWatchRecordMetadata(for: currentItem)
        let displayTitle = meta.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? currentItem.name
            : meta.title

        let server = resolvedServer
        let artworkURL: URL? = server.host.isEmpty
            ? nil
            : EmbyClient.shared.imageURL(server: server, item: currentItem, kind: .primary, maxWidth: 640)

        let durationSeconds: Double = {
            if telemetryBox.duration.isFinite && telemetryBox.duration > 1.0 {
                return telemetryBox.duration
            }
            if currentItem.durationSeconds > 1.0 {
                return currentItem.durationSeconds
            }
            if let ticks = currentResource.mediaSource.runTimeTicks, ticks > 0 {
                return Double(ticks) / 10_000_000.0
            }
            return 0
        }()

        let rawContainer: String = {
            if let container = currentResource.mediaSource.container,
               !container.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return container
            }
            if let localExt = currentResource.localOriginFileURL?.pathExtension, !localExt.isEmpty {
                return localExt
            }
            if !currentResource.streamURL.pathExtension.isEmpty {
                return currentResource.streamURL.pathExtension
            }
            return "mp4"
        }()
        let containerExtension = CastMimeTypes.normalizedExtension(from: rawContainer)

        let stats = telemetryBox.kernelStats
        let kernelVideo = Self.cString(from: stats.video_codec).trimmingCharacters(in: .whitespacesAndNewlines)
        let kernelAudio = Self.cString(from: stats.audio_codec).trimmingCharacters(in: .whitespacesAndNewlines)
        let streams = currentResource.mediaSource.mediaStreams ?? []

        let fallbackVideo = streams.first(where: { $0.type?.caseInsensitiveCompare("Video") == .orderedSame })?.codec
        let videoCodec = kernelVideo.isEmpty ? fallbackVideo : kernelVideo

        let audioStreams = streams.filter { $0.type?.caseInsensitiveCompare("Audio") == .orderedSame }
        let matchedAudioStream = activeAudioAVIndex.flatMap { avIdx in
            audioStreams.first(where: { $0.index == avIdx })
        } ?? audioStreams.first(where: { $0.isDefault == true }) ?? audioStreams.first
        let audioCodec = kernelAudio.isEmpty ? matchedAudioStream?.codec : kernelAudio

        return CastMediaDescriptor(
            itemId: currentItem.id,
            title: displayTitle,
            subtitle: meta.subtitle,
            artworkURL: artworkURL,
            durationSeconds: durationSeconds,
            containerExtension: containerExtension,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            startPositionSeconds: max(0, startSeconds),
            preferredAudioStreamIndex: activeAudioAVIndex
        )
    }

    func loadActiveCastSubtitleAsset() async -> CastSubtitleAsset? {
        await Self.loadCastSubtitleAsset(
            selection: activeSubtitleSelection,
            selectedEmbyIndex: selectedSubIdx,
            localSubtitleName: localExternalSubtitleName,
            resource: currentResource
        )
    }

    private func prepareCastMediaSource(startSeconds: Double) -> CastMediaSource {
        if currentResource.streamURL.isFileURL || currentResource.streamURL.scheme == "file" {
            return .localFile(currentResource.streamURL)
        }
        if currentResource.isLocalOrOfflineMedia, !currentResource.streamURL.path.isEmpty,
           FileManager.default.fileExists(atPath: currentResource.streamURL.path) {
            return .localFile(URL(fileURLWithPath: currentResource.streamURL.path))
        }

        let urlStr = currentResource.streamURL.absoluteString
        let prepared = prepareTurboPlaybackHandle(urlStr: urlStr, startSeconds: startSeconds)
        if let handle = prepared.handle {
            return .turboStream(handle: handle, totalSize: currentResource.mediaSource.size)
        }

        return .remotePassthrough(url: currentResource.streamURL, headers: currentResource.headers)
    }

    private func wireCastPlaybackEndedCallback(expectedItemId: String) {
        castController.onPlaybackEnded = {
            guard !didHandlePlaybackEnded else { return }
            if let activeId = castController.activeItemId, activeId != expectedItemId {
                return
            }
            didHandlePlaybackEnded = true
            isPlaying = false
            isWaitingForSeekOrBuffer = false
            saveCurrentWatchProgress(isFinal: true)

            if let idx = episodesQueue.firstIndex(where: { $0.id == currentItem.id }),
               episodesQueue.indices.contains(idx + 1) {
                let nextEp = episodesQueue[idx + 1]
                let allowsAutoAdvance = (companionBox.companion as? WatchPartyAutoAdvanceGating)?
                    .allowsLocalEpisodeAutoAdvance ?? true
                if allowsAutoAdvance {
                    appState.showToast(
                        L10n.f("player.toast.autoplay_next", "正在自动连播下一集: %@", String(describing: nextEp.name)),
                        icon: "forward.end.fill"
                    )
                    switchToEpisode(nextEp)
                }
            }
        }
    }

    private static let embeddedSubtitleCacheLock = NSLock()
    private static var cachedEmbeddedSubtitleKey: String?
    private static var cachedEmbeddedSubtitleAsset: CastSubtitleAsset?

    private static func loadCastSubtitleAsset(
        selection: PlayerSubtitleSelection,
        selectedEmbyIndex: Int? = nil,
        localSubtitleName: String?,
        resource: ResolvedPlaybackResource
    ) async -> CastSubtitleAsset? {
        switch selection {
        case .off:
            return nil

        case .embedded(let avStreamIndex):
            if let remoteMatch = resource.subtitleURLs.first(where: { item in
                if let embyIdx = selectedEmbyIndex, item.streamIndex == embyIdx { return true }
                return item.streamIndex == avStreamIndex
            }) {
                if let asset = await fetchRemoteCastSubtitle(
                    remoteURL: remoteMatch.url,
                    ext: remoteMatch.codec ?? remoteMatch.url.pathExtension,
                    title: remoteMatch.name,
                    language: remoteMatch.language ?? "zh",
                    resource: resource
                ) {
                    return asset
                }
            }

            let localPath: String? = {
                if resource.streamURL.isFileURL || resource.streamURL.scheme == "file" {
                    return resource.streamURL.path
                }
                if resource.isLocalOrOfflineMedia, !resource.streamURL.path.isEmpty,
                   FileManager.default.fileExists(atPath: resource.streamURL.path) {
                    return resource.streamURL.path
                }
                return nil
            }()
            guard let localPath, !localPath.isEmpty else {
                return nil
            }

            let cacheKey = "\(localPath)#\(avStreamIndex)"
            if let cached = embeddedSubtitleCacheLock.withLock({
                cachedEmbeddedSubtitleKey == cacheKey ? cachedEmbeddedSubtitleAsset : nil
            }) {
                return cached
            }

            let extracted: CastSubtitleAsset? = await Task.detached(priority: .userInitiated) {
                var outBuf: UnsafeMutablePointer<UInt8>? = nil
                var outLen: Int32 = 0
                let rc = localPath.withCString { cPath in
                    dk_cast_extract_subtitle_srt_path(cPath, Int32(avStreamIndex), &outBuf, &outLen)
                }
                guard rc == 0, let buf = outBuf, outLen > 0 else {
                    if let buf = outBuf { dk_cast_remux_free_buffer(buf) }
                    DonbyLogger.shared.log(
                        "投屏内嵌字幕提取跳过或失败 (stream=\(avStreamIndex), rc=\(rc))",
                        level: .warning,
                        subsystem: "Cast"
                    )
                    return nil
                }
                let data = Data(bytes: buf, count: Int(outLen))
                dk_cast_remux_free_buffer(buf)
                let asset = CastSubtitleConverter.makeAsset(
                    data: data,
                    fileExtension: "srt",
                    title: "Embedded #\(avStreamIndex)",
                    language: "zh"
                )
                if asset != nil {
                    DonbyLogger.shared.log(
                        "投屏内嵌字幕提取完成 (stream=\(avStreamIndex), bytes=\(data.count))",
                        level: .info,
                        subsystem: "Cast"
                    )
                }
                return asset
            }.value

            if let extracted {
                embeddedSubtitleCacheLock.withLock {
                    cachedEmbeddedSubtitleKey = cacheKey
                    cachedEmbeddedSubtitleAsset = extracted
                }
            }
            return extracted

        case .localExternal(let fileURL):
            let ext = fileURL.pathExtension
            let title = localSubtitleName ?? fileURL.deletingPathExtension().lastPathComponent
            return await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
                    return nil
                }
                return CastSubtitleConverter.makeAsset(
                    data: data,
                    fileExtension: ext.isEmpty ? nil : ext,
                    title: title.isEmpty ? "Subtitle" : title,
                    language: "zh"
                )
            }.value

        case .remoteExternal(let remoteURL):
            let matchedItem = resource.subtitleURLs.first(where: { $0.url == remoteURL })
            return await fetchRemoteCastSubtitle(
                remoteURL: remoteURL,
                ext: matchedItem?.codec ?? remoteURL.pathExtension,
                title: matchedItem?.name ?? "Subtitle",
                language: matchedItem?.language ?? "zh",
                resource: resource
            )
        }
    }

    private static func fetchRemoteCastSubtitle(
        remoteURL: URL,
        ext: String?,
        title: String,
        language: String,
        resource: ResolvedPlaybackResource
    ) async -> CastSubtitleAsset? {
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 12
        let headers = ResolvedPlaybackResource.sanitizedHeaders(
            resource.headers,
            forTargetURL: remoteURL,
            originURL: resource.originStreamURL ?? resource.streamURL
        )
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty else { return nil }
            return CastSubtitleConverter.makeAsset(
                data: data,
                fileExtension: ext,
                title: title,
                language: language
            )
        } catch {
            DonbyLogger.shared.log(
                "投屏外挂字幕下载失败: \(error.localizedDescription)",
                level: .warning,
                subsystem: "Cast"
            )
            return nil
        }
    }
}
