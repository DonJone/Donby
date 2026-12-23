import SwiftUI
import DonbyCore
import DonbyNetwork
import DonbyKernelC

extension PlayerView {
    static func resolvedTurboPrefetchChunks(prefetchSeconds: Double, bitrateBps: Int64?) -> Int {
        let base = Int(prefetchSeconds * 1.2)
        if let bps = bitrateBps, bps > 0 {
            let bitrateBased = Int((Double(bps) / 8.0 / 524_288.0) * 18.0)
            return max(24, min(360, max(base, min(144, bitrateBased))))
        }
        return max(24, min(360, base))
    }

    func resolveEffectiveBufferedAheadSeconds(
        demuxBuffered: Double,
        currentTime: Double,
        duration: Double
    ) -> Double {
        let base = max(0.0, demuxBuffered)
        guard !currentResource.isLocalOrOfflineMedia,
              let turboHandle = activeTurboHandle,
              duration > 0 else {
            return base
        }
        let remaining = max(0.0, duration - max(0.0, currentTime))
        let progress = turboHandle.store.progressFast()
        let totalSize = progress.totalBytes > 0 ? progress.totalBytes : turboHandle.store.totalSizeFast()
        guard totalSize > 0 else { return min(remaining, base) }
        if progress.isFullyCached {
            return max(base, remaining)
        }
        let cursor = turboHandle.currentReadCursorOffset()
        let contiguousEnd = turboHandle.store.contiguousCachedEndOffset(fromByteOffset: cursor)
        if contiguousEnd >= totalSize {
            return max(base, remaining)
        }
        guard contiguousEnd > cursor else { return min(remaining, base) }
        let extraBytes = Double(contiguousEnd - cursor)
        let avgBytesPerSec = Double(totalSize) / duration
        guard avgBytesPerSec > 0 else { return min(remaining, base) }
        let combined = base + (extraBytes / avgBytesPerSec)
        return min(remaining, max(base, combined))
    }

    func prepareTurboPlaybackHandle(
        urlStr: String,
        startSeconds: Double
    ) -> (handle: TurboStreamByteHandle?, store: TieredAssetChunkStore?, hadWarmCachedHeader: Bool) {
        let lowerURL = urlStr.lowercased()
        let isRemoteHTTPVOD = (lowerURL.hasPrefix("http://") || lowerURL.hasPrefix("https://"))
            && !lowerURL.contains(".m3u8")
            && !lowerURL.contains(".mpd")
        guard appState.turboEnabled && isRemoteHTTPVOD else {
            return (nil, nil, false)
        }

        let activeSrv = resolvedServer
        let assetKey = DonbyTurboCacheEngine.makeAssetKey(
            serverId: activeSrv.id,
            itemId: currentItem.id,
            mediaSourceId: currentResource.mediaSource.id
        )
        let store = DonbyTurboCacheEngine.shared.store(
            for: assetKey,
            maxMemoryBytes: max(64, appState.turboMemoryCacheMB) * 1024 * 1024,
            persistDisk: true
        )
        let hadWarmCachedHeader = store.hasChunk(0)
        if let knownSize = currentResource.mediaSource.size, knownSize > 0 {
            store.setTotalSize(knownSize, sourceURL: urlStr)
        }
        let cachedMeta = appState.formattedWatchRecordMetadata(for: currentItem)
        let cachedPoster = EmbyClient.shared.imageURL(server: activeSrv, item: currentItem, kind: .primary, maxWidth: 400)?.absoluteString
        store.updateCachedMetadata(
            serverId: activeSrv.id,
            itemId: currentItem.id,
            mediaSourceId: currentResource.mediaSource.id,
            displayTitle: cachedMeta.title,
            subtitle: cachedMeta.subtitle,
            posterURLString: cachedPoster,
            itemSnapshot: currentItem,
            mediaSourceSnapshot: currentResource.mediaSource
        )
        let budget = appState.effectiveConnectionBudget(for: activeSrv)
        let enableRedirectCache = appState.enable302Cache && activeSrv.cache302Request
        let redirectKey = EmbyClient.redirectCacheKey(
            serverId: activeSrv.id,
            itemId: currentItem.id,
            mediaSourceId: currentResource.mediaSource.id,
            baseURL: activeSrv.activeBaseURL
        )
        let prefetchChunks = Self.resolvedTurboPrefetchChunks(
            prefetchSeconds: appState.turboPrefetchSeconds,
            bitrateBps: currentResource.mediaSource.bitrate.map(Int64.init)
        )
        let usePrimaryRedirectCache = enableRedirectCache && !autoHideBox.isUsingFallbackCandidate
        let redirectCallback: (@Sendable (URL) -> Void)? = usePrimaryRedirectCache
            ? Self.makeRedirectStoreHandler(key: redirectKey)
            : nil
        let invalidateCallback: (@Sendable () -> Void)? = usePrimaryRedirectCache
            ? Self.makeRedirectInvalidateHandler(key: redirectKey)
            : nil
        let originURL = currentResource.originStreamURL ?? currentResource.streamURL
        let cachedRedirectURL: URL? = {
            guard !autoHideBox.isUsingFallbackCandidate else { return nil }
            if currentResource.originStreamURL != nil && currentResource.originStreamURL != currentResource.streamURL {
                return currentResource.streamURL
            }
            return enableRedirectCache ? NetworkRouteWarmStore.shared.cachedRedirect(for: redirectKey) : nil
        }()
        let remainingFallbackCount = currentResource.fallbackCandidates.reduce(into: 0) { count, candidate in
            if !autoHideBox.triedFallbackURLs.contains(candidate.url.absoluteString) {
                count += 1
            }
        }
        let hasFallbackRoutes = autoHideBox.fallbackAttemptCount < 3 && remainingFallbackCount > 0
        let knownDurationSec = currentItem.durationSeconds > 0
            ? currentItem.durationSeconds
            : Double(currentResource.mediaSource.runTimeTicks ?? 0) / 10_000_000.0
        self.playbackNetworkPriorityToken = DonbyDownloadManager.shared.beginPlaybackNetworkPriority(activeAssetKey: assetKey)
        let handle = TurboStreamByteHandle(
            assetKey: assetKey,
            streamURL: originURL,
            initialRedirectedURL: cachedRedirectURL,
            headers: currentResource.headers,
            store: store,
            knownTotalSize: currentResource.mediaSource.size,
            connectionBudget: budget,
            prefetchAheadChunks: prefetchChunks,
            initialStartSeconds: startSeconds,
            knownDurationSeconds: knownDurationSec,
            hasFallbackRoutes: hasFallbackRoutes,
            onResolvedRedirectURL: redirectCallback,
            onInvalidatedRedirectURL: invalidateCallback
        )
        return (handle, store, hadWarmCachedHeader)
    }

    func resetStartupFallbackContext(for resource: ResolvedPlaybackResource) {
        autoHideBox.triedFallbackURLs.removeAll()
        autoHideBox.fallbackAttemptCount = 0
        autoHideBox.fallbackBaseHeaders = resource.headers
        autoHideBox.fallbackBaseOriginURL = resource.originStreamURL ?? resource.streamURL
        autoHideBox.isUsingFallbackCandidate = false
        autoHideBox.startupAttemptCount = 0
        autoHideBox.startupAuthStripped = resource.routeNote.contains("预切换") && !Self.hasEmbyAuthHeader(resource.headers)
        autoHideBox.startupRouteFailureSummaries.removeAll()
    }

    static func hasEmbyAuthHeader(_ headers: [String: String]) -> Bool {
        headers.keys.contains {
            let lower = $0.lowercased()
            return lower == "authorization" || lower == "x-emby-authorization" || lower == "x-emby-token"
        }
    }

    static func sanitizedUserAgentForLog(_ rawUA: String?) -> String {
        guard let rawUA else { return "default" }
        var cleaned = ""
        cleaned.reserveCapacity(min(rawUA.count, 100))
        for scalar in rawUA.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value != 0x7F {
                cleaned.unicodeScalars.append(scalar)
                if cleaned.count >= 100 { break }
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "default" }
        return PlaybackDiagnosticsRedactor.redact(trimmed)
    }

    func prepareStartupAttemptMetadata(
        urlStr: String,
        isFreshOpenCycle: Bool,
        usedTurbo: Bool,
        budgetDesc: String
    ) -> (attemptIndex: Int, totalAttempts: Int, openLogMessage: String) {
        if isFreshOpenCycle {
            autoHideBox.startupAttemptCount = 0
            autoHideBox.startupRouteFailureSummaries.removeAll()
        }
        autoHideBox.startupAttemptCount += 1
        let attemptIdx = autoHideBox.startupAttemptCount
        let remainingUntried = currentResource.fallbackCandidates.reduce(into: 0) { count, cand in
            if !autoHideBox.triedFallbackURLs.contains(cand.url.absoluteString) {
                count += 1
            }
        }
        let remainingFallbackBudget = max(0, min(3 - autoHideBox.fallbackAttemptCount, remainingUntried))
        let totalAttempts = attemptIdx + remainingFallbackBudget

        let safeRoute = PlaybackDiagnosticsRedactor.redact(currentResource.routeNote)
        let scheme = currentResource.streamURL.scheme?.lowercased()
            ?? (currentResource.isLocalOrOfflineMedia ? "file" : "unknown")
        let sortedHeaderKeys = currentResource.headers.keys.sorted().joined(separator: ",")
        let rawUA = currentResource.headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        let safeUA = Self.sanitizedUserAgentForLog(rawUA)
        let msg = "启动原生播放内核 (attempt=\(attemptIdx)/\(totalAttempts), route=\(safeRoute), turbo=\(usedTurbo), scheme=\(scheme), headerKeys=[\(sortedHeaderKeys)], ua=\(safeUA), authStripped=\(autoHideBox.startupAuthStripped), budget=\(budgetDesc), URL: \(PlaybackDiagnosticsRedactor.redact(urlStr)))"
        return (attemptIdx, totalAttempts, msg)
    }

    nonisolated static func copyKernelLastOpenError(handle: OpaquePointer) -> String? {
        var errBuf = [CChar](repeating: 0, count: 512)
        let written = errBuf.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return dk_player_copy_last_open_error(handle, base, Int32(buf.count))
        }
        guard written > 0 else { return nil }
        let raw = String(cString: errBuf).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return PlaybackDiagnosticsRedactor.redact(raw)
    }

    func recordAndFormatStartupOpenFailure(
        attemptIndex: Int,
        totalAttempts: Int,
        usedTurbo: Bool,
        kernelReturnCode: Int32,
        elapsedMs: Int,
        chunk0Status: Int,
        turboErrorSummary: String?,
        kernelErrorSummary: String?
    ) -> String {
        let safeRoute = PlaybackDiagnosticsRedactor.redact(currentResource.routeNote)
        let safeTurboErr = turboErrorSummary.map { PlaybackDiagnosticsRedactor.redact($0) }
        let safeKernelErr = kernelErrorSummary.map { PlaybackDiagnosticsRedactor.redact($0) }
        let conciseReason: String = {
            if usedTurbo, let safeTurboErr, !safeTurboErr.isEmpty {
                return safeTurboErr
            }
            if let safeKernelErr, !safeKernelErr.isEmpty {
                return safeKernelErr
            }
            if usedTurbo && chunk0Status > 0 {
                return "HTTP \(chunk0Status)"
            }
            return "code \(kernelReturnCode)"
        }()
        autoHideBox.startupRouteFailureSummaries.append("\(safeRoute) -> \(conciseReason)")

        var parts = [
            "route=\(safeRoute)",
            "attempt=\(attemptIndex)/\(totalAttempts)",
            "turbo=\(usedTurbo)",
            "code=\(kernelReturnCode)",
            "elapsedMs=\(elapsedMs)",
            "turboChunk0Status=\(chunk0Status)"
        ]
        if let safeTurboErr, !safeTurboErr.isEmpty {
            parts.append("turboErr=\(safeTurboErr)")
        }
        if let safeKernelErr, !safeKernelErr.isEmpty {
            parts.append("kernelErr=\(safeKernelErr)")
        }
        DonbyLogger.shared.log(
            "内核打开视频流失败 (\(parts.joined(separator: ", ")))",
            level: .error,
            subsystem: "Player"
        )
        return conciseReason
    }

    func handleStartupOpenFailure(
        validHandle: OpaquePointer,
        urlStr: String,
        startSeconds: Double,
        allowWarmCacheRetry: Bool,
        hadWarmCachedHeader: Bool,
        resetHealthPolicy: Bool,
        attemptIndex: Int,
        totalAttempts: Int,
        preparedTurboHandle: TurboStreamByteHandle?,
        preparedTurboStore: TieredAssetChunkStore?,
        kernelReturnCode: Int32,
        elapsedMs: Int,
        chunk0Status: Int,
        turboErrorSummary: String?,
        kernelErrorSummary: String?
    ) {
        let failureReason = recordAndFormatStartupOpenFailure(
            attemptIndex: attemptIndex,
            totalAttempts: totalAttempts,
            usedTurbo: preparedTurboHandle != nil,
            kernelReturnCode: kernelReturnCode,
            elapsedMs: elapsedMs,
            chunk0Status: chunk0Status,
            turboErrorSummary: turboErrorSummary,
            kernelErrorSummary: kernelErrorSummary
        )
        activeTurboHandle = nil
        let addr = UInt(bitPattern: validHandle)
        Task.detached(priority: .userInitiated) {
            if let ptr = OpaquePointer(bitPattern: addr) {
                dk_player_destroy(ptr)
            }
        }
        if allowWarmCacheRetry && hadWarmCachedHeader, let store = preparedTurboStore {
            DonbyLogger.shared.log("检测到缓存文件头解析失败，自动清理探测分片并重试 (\(store.assetKey))", level: .warning, subsystem: "Player")
            preparedTurboHandle?.abort()
            store.invalidateProbeChunks()
            startNativeKernelPlayback(startSeconds: startSeconds, allowWarmCacheRetry: false, resetHealthPolicy: resetHealthPolicy)
            return
        }
        if let fallback = prepareNextStartupFallbackResource(
            failedURLString: urlStr,
            usedTurbo: preparedTurboHandle != nil,
            chunk0StatusCode: chunk0Status,
            kernelReturnCode: kernelReturnCode,
            store: preparedTurboStore
        ) {
            preparedTurboHandle?.abort()
            DonbyLogger.shared.log(
                "主线路打开失败(\(failureReason))，自动回退至备用路线 [\(fallback.routeNote)] (URL: \(PlaybackDiagnosticsRedactor.redact(fallback.url.absoluteString)))",
                level: .warning,
                subsystem: "Player"
            )
            startNativeKernelPlayback(startSeconds: startSeconds, allowWarmCacheRetry: false, resetHealthPolicy: resetHealthPolicy)
            return
        }
        preparedTurboHandle?.abort()
        if !autoHideBox.startupRouteFailureSummaries.isEmpty {
            let summaryLine = autoHideBox.startupRouteFailureSummaries.joined(separator: "; ")
            DonbyLogger.shared.log("所有可用播放路线均打开失败: \(PlaybackDiagnosticsRedactor.redact(summaryLine))", level: .error, subsystem: "Player")
        }
        releasePlaybackNetworkPriority()
        autoHideBox.audioRouteCoordinator.didStopOrEnd(clearNowPlaying: true)
        if let kernelDetail = kernelErrorSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kernelDetail.isEmpty {
            let safeDetail = PlaybackDiagnosticsRedactor.redact(kernelDetail)
            openingErrorMessage = L10n.f("player.error.kernel_detail_with_code", "%1$@ (错误码: %2$lld)", String(describing: safeDetail), Int(kernelReturnCode))
        } else {
            openingErrorMessage = L10n.f("player.error.parse_stream_failed", "解析流媒体格式失败 (错误码: %lld)，请检查网络连接或更换线路", Int(kernelReturnCode))
        }
        isOpeningMedia = false
    }

    func prepareNextStartupFallbackResource(
        failedURLString: String,
        usedTurbo: Bool,
        chunk0StatusCode: Int,
        kernelReturnCode: Int32,
        store: TieredAssetChunkStore?
    ) -> PlaybackStreamCandidate? {
        guard !currentResource.isLocalOrOfflineMedia else { return nil }
        let lower = failedURLString.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        let eligible = (kernelReturnCode < 0) || (usedTurbo && chunk0StatusCode >= 400)
        guard eligible, autoHideBox.fallbackAttemptCount < 3 else { return nil }

        if autoHideBox.fallbackBaseHeaders == nil {
            autoHideBox.fallbackBaseHeaders = currentResource.headers
            autoHideBox.fallbackBaseOriginURL = currentResource.originStreamURL ?? currentResource.streamURL
        }
        autoHideBox.triedFallbackURLs.insert(failedURLString)
        if let origStr = currentResource.originStreamURL?.absoluteString {
            autoHideBox.triedFallbackURLs.insert(origStr)
        }

        guard let candidate = currentResource.fallbackCandidates.first(where: {
            !autoHideBox.triedFallbackURLs.contains($0.url.absoluteString)
        }) else {
            return nil
        }

        autoHideBox.triedFallbackURLs.insert(candidate.url.absoluteString)
        autoHideBox.fallbackAttemptCount += 1
        autoHideBox.isUsingFallbackCandidate = true

        let activeSrv = resolvedServer
        if appState.enable302Cache && activeSrv.cache302Request {
            let redirectKey = EmbyClient.redirectCacheKey(
                serverId: activeSrv.id,
                itemId: currentItem.id,
                mediaSourceId: currentResource.mediaSource.id,
                baseURL: activeSrv.activeBaseURL
            )
            NetworkRouteWarmStore.shared.invalidateRedirect(for: redirectKey)
            Task { await RedirectCacheStore.shared.invalidateRedirect(for: redirectKey) }
        }
        store?.invalidateProbeChunks()

        let baseHeaders = autoHideBox.fallbackBaseHeaders ?? currentResource.headers
        let baseOriginURL = autoHideBox.fallbackBaseOriginURL ?? currentResource.originStreamURL ?? currentResource.streamURL
        var sanitizedHeaders = ResolvedPlaybackResource.sanitizedHeaders(
            baseHeaders,
            forTargetURL: candidate.url,
            originURL: baseOriginURL
        )
        if !sanitizedHeaders.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            sanitizedHeaders["User-Agent"] = EmbyClient.shared.standardUserAgent
        }
        autoHideBox.startupAuthStripped = Self.hasEmbyAuthHeader(baseHeaders) && !Self.hasEmbyAuthHeader(sanitizedHeaders)
        currentResource = ResolvedPlaybackResource(
            streamURL: candidate.url,
            originStreamURL: candidate.url,
            downloadURL: currentResource.downloadURL,
            headers: sanitizedHeaders,
            playSessionId: currentResource.playSessionId,
            mediaSource: currentResource.mediaSource,
            subtitleURLs: currentResource.subtitleURLs,
            isDirectStream: candidate.isDirectStream,
            routeNote: candidate.routeNote,
            fallbackCandidates: currentResource.fallbackCandidates,
            strmUsePath: currentResource.strmUsePath,
            cache302Enabled: currentResource.cache302Enabled,
            defer302Probe: currentResource.defer302Probe
        )
        return candidate
    }

    func computePreOpenTrackHints(
        audioIdx: Int?,
        subIdx: Int?,
        isExplicitSubOff: Bool
    ) -> (preAudioHint: Int32, preSubHint: Int32, preExternalSub: SubtitleResourceItem?) {
        let preAudioHint: Int32 = {
            guard let req = audioIdx else { return -1 }
            if let matched = embyAudioStreams.first(where: { $0.index == req }),
               let idx = matched.index {
                return Int32(idx)
            }
            return Int32(req)
        }()

        if isExplicitSubOff {
            return (preAudioHint, -2, nil)
        }

        let embeddedSubs = embySubtitleStreams.filter { $0.isExternal != true }
        var preOptions: [PlayerSubtitleTrackOption] = []
        for s in embeddedSubs {
            guard let idx = s.index else { continue }
            preOptions.append(PlayerSubtitleTrackOption(
                id: "pre-emb-\(idx)",
                selection: .embedded(avStreamIndex: idx),
                embyIndex: idx,
                label: s.readableLabel,
                badge: s.codec?.uppercased(),
                externalItem: nil,
                language: s.language,
                codec: s.codec,
                isDefault: s.isDefault == true
            ))
        }
        var seenURLs = Set<String>()
        for ext in currentResource.subtitleURLs where ext.isExternal || embeddedSubs.isEmpty {
            guard seenURLs.insert(ext.url.absoluteString).inserted else { continue }
            preOptions.append(PlayerSubtitleTrackOption(
                id: "pre-ext-\(ext.id)",
                selection: .remoteExternal(url: ext.url),
                embyIndex: ext.streamIndex,
                label: ext.name,
                badge: L10n.t("subtitle.badge.external", "外挂"),
                externalItem: ext,
                language: ext.language,
                codec: ext.codec,
                isDefault: false
            ))
        }
        let preCandidates = preOptions.map(\.trackCandidate)

        let resolveHint: (PlayerSubtitleTrackOption) -> (Int32, Int32, SubtitleResourceItem?) = { opt in
            switch opt.selection {
            case .embedded(let avIdx):
                return (preAudioHint, Int32(avIdx), nil)
            case .remoteExternal:
                return (preAudioHint, -2, opt.externalItem)
            case .off, .localExternal:
                return (preAudioHint, -2, nil)
            }
        }

        if let reqSub = subIdx, reqSub >= 0 {
            if let opt = preOptions.first(where: { $0.embyIndex == reqSub }) {
                return resolveHint(opt)
            }
            return (preAudioHint, Int32(reqSub), nil)
        }

        if let remembered = appState.resolvedScopedPrimarySubtitleMemory(serverId: session.server.id, item: currentItem) {
            if remembered.isDisabled || remembered.localFilePath != nil {
                return (preAudioHint, -2, nil)
            }
            if let matchedIdx = SubtitleTrackMatcher.bestMatchIndex(in: preCandidates, for: remembered) {
                return resolveHint(preOptions[matchedIdx])
            }
        }

        let activeAudio: MediaStream? = {
            if let req = audioIdx, let matched = embyAudioStreams.first(where: { $0.index == req }) {
                return matched
            }
            return embyAudioStreams.first(where: { $0.isDefault == true }) ?? embyAudioStreams.first
        }()
        let audioTitle = [activeAudio?.displayLanguage, activeAudio?.title, activeAudio?.displayTitle]
            .compactMap { $0 }
            .joined(separator: " ")
        let rawAudioLang = activeAudio?.language
        let untaggedLangs: Set<String> = ["", "und", "unknown", "none", "mis", "mul", "zxx"]
        let normalizedRawAudio = (rawAudioLang ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let videoFallbackLang = (currentResource.mediaSource.mediaStreams ?? currentItem.allStreams)
            .first(where: { $0.type?.lowercased() == "video" })?.language
        let audioLanguage = untaggedLangs.contains(normalizedRawAudio) ? (videoFallbackLang ?? rawAudioLang) : rawAudioLang
        let origin = SubtitleMediaOriginContext.detect(
            originalTitle: appState.resolvedOriginalTitle(for: currentItem),
            audioLanguage: audioLanguage,
            audioTitle: audioTitle.isEmpty ? nil : audioTitle
        )

        let defaultPlan = SubtitleTrackMatcher.defaultSelectionPlan(in: preCandidates, origin: origin)
        let planHasChineseOrBilingual: Bool = {
            guard let planPriIdx = defaultPlan.primaryIndex, preCandidates.indices.contains(planPriIdx) else { return false }
            let c = preCandidates[planPriIdx]
            return defaultPlan.primaryIsBilingual || SubtitleLanguageBucket.detect(language: c.language, title: c.title).isChinese
        }()

        if planHasChineseOrBilingual, let planPriIdx = defaultPlan.primaryIndex {
            return resolveHint(preOptions[planPriIdx])
        }
        if let globalPref = appState.resolvedGlobalPrimarySubtitleFallback(),
           let matchedIdx = SubtitleTrackMatcher.bestMatchIndex(in: preCandidates, for: globalPref) {
            return resolveHint(preOptions[matchedIdx])
        }
        if let fallbackIdx = defaultPlan.primaryIndex {
            return resolveHint(preOptions[fallbackIdx])
        }
        return (preAudioHint, -1, nil)
    }

    nonisolated static func makeRedirectStoreHandler(key: String) -> @Sendable (URL) -> Void {
        { finalURL in
            Task {
                await RedirectCacheStore.shared.storeRedirect(finalURL, for: key)
            }
        }
    }

    nonisolated static func makeRedirectInvalidateHandler(key: String) -> @Sendable () -> Void {
        {
            Task {
                await RedirectCacheStore.shared.invalidateRedirect(for: key)
            }
        }
    }
}
