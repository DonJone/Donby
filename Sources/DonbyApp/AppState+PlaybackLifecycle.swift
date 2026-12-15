import Foundation
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyMetalRenderer

extension AppState {
    public func cancelPendingPlaybackStart() {
        guard isStartingPlayback else { return }
        playbackStartGeneration &+= 1
        pendingPlaybackKey = nil
        isStartingPlayback = false
    }

    public func startPlayback(
        item: EmbyItem,
        episodesQueue: [EmbyItem] = [],
        preferredSourceId: String? = nil,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        subtitleExplicitlyOff: Bool = false,
        fromBeginning: Bool = false,
        preferOffline: Bool = false,
        serverOverride: EmbyServerConfig? = nil
    ) async {
        let preferredServerLookupId = serverOverride?.id ?? activeServer?.id
        let directOfflineMatch = DonbyDownloadManager.shared.completedEntry(
            for: item.id,
            serverId: preferredServerLookupId,
            mediaSourceId: preferredSourceId
        ) ?? DonbyDownloadManager.shared.completedEntry(for: item.id, mediaSourceId: preferredSourceId)
        var seriesOfflineMatch: DownloadEntry? = nil
        if directOfflineMatch == nil && item.isSeries {
            for entry in DonbyDownloadManager.shared.entries where entry.status == .completed {
                let snap = entry.hydratedItemSnapshot
                if (snap.seriesId == item.id || snap.seriesName == item.name),
                   DonbyDownloadManager.shared.completedEntry(
                       for: entry.itemId,
                       serverId: entry.serverId,
                       mediaSourceId: entry.mediaSourceId
                   ) != nil {
                    seriesOfflineMatch = entry
                    break
                }
            }
        }
        let offlineServerMatch = directOfflineMatch ?? seriesOfflineMatch

        let resolvedServer: EmbyServerConfig
        if let matched = resolvedOwningServer(
            for: item,
            preferredServer: serverOverride,
            offlineServerId: offlineServerMatch?.serverId
        ) {
            resolvedServer = matched
        } else if offlineServerMatch != nil {
            resolvedServer = EmbyServerConfig(
                name: offlineServerMatch?.serverName ?? L10n.t("app.playback.text.001", "离线播放"),
                host: "",
                username: ""
            )
        } else {
            showToast(L10n.t("app.playback.toast.002", "请先配置服务器信息"), icon: "exclamationmark.triangle.fill", isError: true)
            return
        }
        var server = resolvedServer
        let startKey = "\(server.id.uuidString)|\(item.id)|\(preferredSourceId ?? "")|\(fromBeginning)"
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if isStartingPlayback,
           pendingPlaybackKey == startKey,
           nowUptime - pendingPlaybackTimestamp < 2.5 {
            return
        }
        if activePlayback != nil,
           lastCompletedPlaybackKey == startKey,
           nowUptime - lastCompletedPlaybackTimestamp < 1.5 {
            return
        }

        playbackStartGeneration &+= 1
        let currentStartGen = playbackStartGeneration
        // Cached/idempotent: guarantees deep-link opens never compile shaders on the CVDisplayLink thread.
        Task.detached(priority: .userInitiated) { DKMetalLayerView.prewarmPipelines() }
        pendingPlaybackKey = startKey
        pendingPlaybackTimestamp = nowUptime
        if !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let now = Date()
            server.lastWatchedDate = now
            updateServerLastWatchedDate(for: server.id, date: now)
        }

        isStartingPlayback = true
        defer {
            if currentStartGen == playbackStartGeneration {
                isStartingPlayback = false
                pendingPlaybackKey = nil
            }
        }

        DonbyLogger.shared.log("准备播放媒体: \(item.name) (ID: \(item.id))", level: .info, subsystem: "Playback")

        do {
            var targetItem = item
            var resolvedQueue = episodesQueue
            if item.isSeries {
                let trimmedHost = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
                let needsOfflineScan = preferOffline
                    || trimmedHost.isEmpty
                    || DonbyDownloadManager.shared.statusIndex.isItemDownloaded(item)
                let offlineLibraryGroup: OfflineLibraryGroup?
                if needsOfflineScan {
                    let entries = DonbyDownloadManager.shared.entries
                    let targetId = item.id
                    let targetName = item.name
                    offlineLibraryGroup = await Task.detached(priority: .userInitiated) {
                        DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: entries)
                            .first(where: { $0.displayItem.id == targetId || $0.displayItem.name == targetName })
                    }.value
                    guard currentStartGen == playbackStartGeneration else { return }
                } else {
                    offlineLibraryGroup = nil
                }

                let eps: [EmbyItem]
                if (preferOffline || trimmedHost.isEmpty),
                   let offlineGroup = offlineLibraryGroup {
                    let allOfflineEps = offlineGroup.episodesBySeason.keys.sorted().flatMap { seasonKey in
                        (offlineGroup.episodesBySeason[seasonKey] ?? []).sorted {
                            ($0.indexNumber ?? 0) < ($1.indexNumber ?? 0)
                        }
                    }
                    eps = allOfflineEps
                    if !allOfflineEps.isEmpty {
                        resolvedQueue = allOfflineEps
                        targetItem = allOfflineEps.first(where: { !isItemWatchedOfflineOrLocal($0) }) ?? allOfflineEps[0]
                    }
                } else {
                    do {
                        if isUsingUHDExtension(for: server), let ext = DonbyAppExtensionCenter.shared.plugin {
                            let extRes = try await ext.resolveSeriesStartEpisode(server: server, seriesItem: item)
                            eps = extRes.episodes
                            if let exact = extRes.preferredTarget {
                                targetItem = exact
                            }
                        } else {
                            eps = try await EmbyClient.shared.fetchEpisodes(server: server, seriesId: item.id)
                        }
                    } catch {
                        if let offlineGroup = offlineLibraryGroup {
                            let allOfflineEps = offlineGroup.episodesBySeason.keys.sorted().flatMap { seasonKey in
                                (offlineGroup.episodesBySeason[seasonKey] ?? []).sorted {
                                    ($0.indexNumber ?? 0) < ($1.indexNumber ?? 0)
                                }
                            }
                            if !allOfflineEps.isEmpty {
                                DonbyLogger.shared.log("远端剧集拉取失败，自动回退至本地离线剧集: \(error.localizedDescription)", level: .warning, subsystem: "Playback")
                                eps = allOfflineEps
                                resolvedQueue = allOfflineEps
                                targetItem = allOfflineEps.first(where: { !isItemWatchedOfflineOrLocal($0) }) ?? allOfflineEps[0]
                            } else {
                                throw error
                            }
                        } else {
                            throw error
                        }
                    }
                }
                guard currentStartGen == playbackStartGeneration else { return }
                if resolvedQueue.isEmpty && !eps.isEmpty {
                    resolvedQueue = eps
                }
                if targetItem.id == item.id {
                    if let firstUnwatched = eps.first(where: { !isItemWatchedOfflineOrLocal($0) }) ?? eps.first {
                        targetItem = firstUnwatched
                    }
                }
            }

            DonbyLogger.shared.log("解析播放资源地址 (目标: \(targetItem.name))", level: .info, subsystem: "Playback")
            let resource: ResolvedPlaybackResource
            if let offlineEntry = DonbyDownloadManager.shared.completedEntry(
                for: targetItem.id,
                serverId: server.id,
                mediaSourceId: preferredSourceId
            ) ?? DonbyDownloadManager.shared.completedEntry(for: targetItem.id, mediaSourceId: preferredSourceId),
               let offlineRes = DonbyDownloadManager.shared.offlinePlayableResource(for: offlineEntry) {
                resource = offlineRes
            } else if let fastCached = PlaybackIntentCoordinator.shared.cachedResolvedResource(
                server: server,
                itemId: targetItem.id,
                preferredSourceId: preferredSourceId,
                preferredPreset: preferredVersionPreset,
                enable302Cache: enable302Cache && server.cache302Request
            ), (fastCached.isDirectStream || (audioStreamIndex == nil && subtitleStreamIndex == nil)) {
                // 0ms synchronous fast-table hit (warmed on DetailView, episode hover/focus, or Home continue-watching)
                resource = fastCached
                DonbyNetworkSession.prewarmEdgeOrigin(fastCached.streamURL, laneCount: 4)
            } else {
                PlaybackIntentCoordinator.shared.warmServerOnConnectOrLaunch(server: server)
                resource = try await PlaybackIntentCoordinator.shared.resolveAndCacheResource(
                    server: server,
                    item: targetItem,
                    preferredSourceId: preferredSourceId,
                    preferredPreset: preferredVersionPreset,
                    audioStreamIndex: audioStreamIndex,
                    subtitleStreamIndex: subtitleStreamIndex,
                    enable302Cache: enable302Cache,
                    defer302ProbeWhenTurbo: turboEnabled
                )
            }
            guard currentStartGen == playbackStartGeneration else { return }

            let startSec = fromBeginning
                ? 0
                : TraktSyncManager.shared.reconciledResumeSeconds(
                    for: targetItem,
                    localOrServerSeconds: targetItem.resumePositionSeconds
                )
            let remotePoster = EmbyClient.shared.imageURL(server: server, item: targetItem, kind: .primary, maxWidth: 320)?.absoluteString

            let recTitle: String
            let recSubtitle: String?
            if targetItem.isEpisode {
                var sName = targetItem.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines)
                if sName == nil || sName!.isEmpty {
                    sName = cachedSeriesNames[targetItem.id] ?? cachedSeriesNames[targetItem.seriesId ?? ""]
                }
                if (sName == nil || sName!.isEmpty), let sid = targetItem.seriesId, !sid.isEmpty {
                    let capturedTarget = targetItem
                    let capturedServer = server
                    Task { [weak self] in
                        let seriesDetail: EmbyItem? = if let ext = DonbyMediaServiceRegistry.shared.provider(for: capturedServer.type) {
                            try? await ext.fetchItemDetail(server: capturedServer, item: EmbyItem(id: sid, name: "", type: "Series", uhdMediaType: "tv"))
                        } else {
                            try? await EmbyClient.shared.fetchItemDetail(server: capturedServer, itemId: sid)
                        }
                        if let seriesDetail, !seriesDetail.name.isEmpty {
                            await MainActor.run {
                                TraktSyncManager.shared.registerSeriesMetadata(seriesDetail)
                                self?.cachedSeriesNames[capturedTarget.id] = seriesDetail.name
                                self?.cachedSeriesNames[sid] = seriesDetail.name
                                self?.saveCachedSeriesNamesToDisk()
                            }
                        }
                    }
                } else if let s = sName, !s.isEmpty {
                    cachedSeriesNames[targetItem.id] = s
                    if let sid = targetItem.seriesId { cachedSeriesNames[sid] = s }
                    Task { @MainActor [weak self] in self?.saveCachedSeriesNamesToDisk() }
                }
                let meta = formattedWatchRecordMetadata(for: targetItem, resolvedSeriesName: sName)
                recTitle = meta.title
                recSubtitle = meta.subtitle
            } else {
                let meta = formattedWatchRecordMetadata(for: targetItem)
                recTitle = meta.title
                recSubtitle = meta.subtitle
            }

            DonbyLogger.shared.log("媒体流解析成功: \(PlaybackDiagnosticsRedactor.redact(resource.streamURL.absoluteString)) [\(resource.diagnosticSummary)]", level: .info, subsystem: "Playback")
            lastCompletedPlaybackKey = startKey
            lastCompletedPlaybackTimestamp = ProcessInfo.processInfo.systemUptime
            self.activePlayback = ActivePlaybackSession(
                server: server,
                item: targetItem,
                episodesQueue: resolvedQueue.isEmpty ? [targetItem] : resolvedQueue,
                resource: resource,
                startPositionSeconds: startSec,
                selectedAudioIndex: audioStreamIndex,
                selectedSubtitleIndex: subtitleStreamIndex,
                subtitleExplicitlyOff: subtitleExplicitlyOff
            )
            // Non-critical watch-history write deferred until after activePlayback is published.
            Task { @MainActor [weak self] in
                self?.recordWatch(
                    title: recTitle,
                    subtitle: recSubtitle,
                    posterKey: nil,
                    posterURL: remotePoster,
                    position: startSec,
                    duration: targetItem.durationSeconds > 0 ? targetItem.durationSeconds : 7200,
                    sourceType: "Emby",
                    embyItemId: targetItem.id,
                    resolutionTag: targetItem.resolutionBadge ?? "4K UHD",
                    mediaType: targetItem.type,
                    seriesId: targetItem.seriesId,
                    serverId: server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : server.id
                )
            }
        } catch {
            guard currentStartGen == playbackStartGeneration else { return }
            DonbyLogger.shared.log("获取播放流失败: \(error.localizedDescription)", level: .error, subsystem: "Playback")
            showToast(L10n.f("app.playback.toast.003", "获取播放流失败: %@", "\(error.localizedDescription)"), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    public func playDirectURL(url: URL, title: String, startSeconds: Double = 0) {
        let scheme = url.scheme?.lowercased() ?? ""
        let isLocal = url.isFileURL || scheme == "file" || (scheme.isEmpty && url.path.hasPrefix("/"))
        if isLocal && startSeconds == 0,
           let offlineEntry = DonbyDownloadManager.shared.completedEntry(forLocalVideoPath: url.path) {
            playOfflineDownload(offlineEntry, fromBeginning: false)
            return
        }

        let isStrmFile = isLocal && url.pathExtension.lowercased() == "strm"
        let resolvedTargetURL: URL
        let resolvedHeaders: [String: String]
        let resolvedRouteNote: String
        let resolvedTargetIsLocal: Bool

        if isStrmFile {
            do {
                let strm = try StrmFileParser.resolve(fileURL: url)
                resolvedTargetURL = strm.targetURL
                resolvedHeaders = strm.headers
                resolvedTargetIsLocal = !strm.isRemote
                resolvedRouteNote = strm.isRemote ? L10n.t("app.playback.text.005", "STRM 远程直链") : L10n.t("app.playback.text.004", "STRM 本地映射")
            } catch {
                DonbyLogger.shared.log("STRM 解析失败: \(error.localizedDescription)", level: .error, subsystem: "Playback")
                showToast(error.localizedDescription, icon: "exclamationmark.triangle.fill", isError: true)
                return
            }
        } else {
            resolvedTargetURL = url
            resolvedHeaders = [:]
            resolvedTargetIsLocal = isLocal
            resolvedRouteNote = isLocal ? L10n.t("app.playback.text.007", "本地文件") : L10n.t("app.playback.text.006", "网络链接")
        }

        playbackStartGeneration &+= 1
        let parsed = MediaTitleParser.parse(rawName: title)
        let resolvedTitle = isLocal ? parsed.mainTitle : title
        let resolvedSubtitle = isLocal ? parsed.subTitle : (url.isFileURL ? L10n.t("app.playback.text.007", "本地文件") : L10n.t("app.playback.text.006", "网络链接"))

        let server = EmbyServerConfig(name: "本地播放", host: "", username: "")
        let targetExt = resolvedTargetURL.pathExtension
        let dummySource = MediaSourceInfo(
            id: UUID().uuidString,
            name: targetExt.isEmpty ? "Direct Stream" : targetExt.uppercased(),
            path: resolvedTargetIsLocal ? resolvedTargetURL.path : resolvedTargetURL.absoluteString,
            container: targetExt.isEmpty ? "mp4" : targetExt
        )
        let dummyItem = EmbyItem(
            id: UUID().uuidString,
            name: resolvedTitle,
            type: "Video",
            container: dummySource.container,
            mediaSources: [dummySource]
        )
        let resource = ResolvedPlaybackResource(
            streamURL: resolvedTargetURL,
            localOriginFileURL: isStrmFile ? url : nil,
            headers: resolvedHeaders,
            playSessionId: "direct-\(UUID().uuidString)",
            mediaSource: dummySource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: resolvedRouteNote
        )
        let targetStreamKey = isLocal ? url.path : url.absoluteString
        let targetRecId = isLocal ? "local:\(url.path)" : "url:\(url.absoluteString)"
        let existingRecord = watchHistoryStore.watchHistory.first {
            $0.id == targetRecId || $0.streamURLString == targetStreamKey
        }
        let preservedDuration = (existingRecord?.durationSeconds ?? 0) > 0 ? existingRecord!.durationSeconds : 3600
        let preservedPosterKey = existingRecord?.posterKey
        self.activePlayback = ActivePlaybackSession(
            server: server,
            item: dummyItem,
            episodesQueue: [dummyItem],
            resource: resource,
            startPositionSeconds: startSeconds,
            selectedAudioIndex: nil,
            selectedSubtitleIndex: nil
        )
        // Non-critical recents/watch-history writes deferred until after activePlayback is published.
        Task { @MainActor [weak self] in
            self?.addRecentMedia(name: resolvedTitle, urlString: targetStreamKey, isLocal: isLocal)
            self?.recordWatch(
                title: resolvedTitle,
                subtitle: resolvedSubtitle,
                posterKey: preservedPosterKey,
                position: startSeconds,
                duration: preservedDuration,
                sourceType: isLocal ? "本地文件" : "网络直链",
                streamURLString: targetStreamKey,
                resolutionTag: isLocal ? "本地 4K" : "在线原画"
            )
        }
    }

    public func copyStreamDirectURL(
        item: EmbyItem,
        preferredSourceId: String? = nil,
        serverOverride: EmbyServerConfig? = nil
    ) async {
        guard let server = resolvedOwningServer(for: item, preferredServer: serverOverride) else { return }
        do {
            let resource: ResolvedPlaybackResource = if let ext = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
                try await ext.resolvePlaybackResource(
                    server: server,
                    item: item,
                    preferredSourceId: preferredSourceId,
                    preferredPreset: preferredVersionPreset,
                    enable302Cache: enable302Cache && server.cache302Request
                )
            } else {
                try await EmbyClient.shared.resolvePlaybackResource(
                    server: server,
                    item: item,
                    preferredSourceId: preferredSourceId,
                    enable302Cache: enable302Cache
                )
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(resource.streamURL.absoluteString, forType: .string)
            showToast(L10n.t("app.playback.toast.008", "已复制媒体直链"), icon: "doc.on.doc.fill")
        } catch {
            showToast(L10n.f("app.playback.toast.009", "解析播放链接失败: %@", "\(error.localizedDescription)"), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    private func reconciledOfflineResumeSeconds(for item: EmbyItem, localPath: String?) -> Double {
        var best = item.resumePositionSeconds
        if let record = watchHistoryStore.watchHistory.first(where: { rec in
            if rec.embyItemId == item.id { return true }
            if let localPath, !localPath.isEmpty, let recURL = rec.streamURLString {
                let norm = recURL.hasPrefix("file://") ? (URL(string: recURL)?.path ?? recURL) : recURL
                return norm == localPath
            }
            return false
        }), record.progressRatio > 0, record.progressRatio < 0.92 {
            best = max(best, record.positionSeconds)
        }
        return TraktSyncManager.shared.reconciledResumeSeconds(for: item, localOrServerSeconds: best)
    }

    private func launchOfflinePlayback(
        targetItem: EmbyItem,
        episodesQueue: [EmbyItem],
        server: EmbyServerConfig,
        resource: ResolvedPlaybackResource,
        fromBeginning: Bool
    ) {
        let startKey = "offline|\(server.id.uuidString)|\(targetItem.id)|\(resource.mediaSource.id)|\(fromBeginning)"
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if isStartingPlayback,
           pendingPlaybackKey == startKey,
           nowUptime - pendingPlaybackTimestamp < 2.5 {
            return
        }
        if activePlayback != nil,
           lastCompletedPlaybackKey == startKey,
           nowUptime - lastCompletedPlaybackTimestamp < 1.5 {
            return
        }

        playbackStartGeneration &+= 1
        pendingPlaybackKey = startKey
        pendingPlaybackTimestamp = nowUptime

        let startSec = fromBeginning ? 0 : reconciledOfflineResumeSeconds(for: targetItem, localPath: resource.streamURL.path)
        let resolvedSeriesName = targetItem.seriesName ?? cachedSeriesNames[targetItem.id] ?? cachedSeriesNames[targetItem.seriesId ?? ""]
        let meta = formattedWatchRecordMetadata(for: targetItem, resolvedSeriesName: resolvedSeriesName)
        let posterURL = targetItem.uhdPosterURL ?? EmbyClient.shared.imageURL(server: server, item: targetItem, kind: .primary, maxWidth: 320)?.absoluteString

        lastCompletedPlaybackKey = startKey
        lastCompletedPlaybackTimestamp = nowUptime
        self.activePlayback = ActivePlaybackSession(
            server: server,
            item: targetItem,
            episodesQueue: episodesQueue.isEmpty ? [targetItem] : episodesQueue,
            resource: resource,
            startPositionSeconds: startSec,
            selectedAudioIndex: nil,
            selectedSubtitleIndex: nil
        )
        // Non-critical watch-history write deferred until after activePlayback is published.
        Task { @MainActor [weak self] in
            self?.recordWatch(
                title: meta.title,
                subtitle: meta.subtitle,
                posterKey: nil,
                posterURL: posterURL,
                position: startSec,
                duration: targetItem.durationSeconds > 0 ? targetItem.durationSeconds : 7200,
                sourceType: "Emby",
                embyItemId: targetItem.id,
                resolutionTag: targetItem.resolutionBadge ?? "4K UHD",
                mediaType: targetItem.type,
                seriesId: targetItem.seriesId,
                serverId: server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : server.id
            )
        }
    }

    public func playOfflineDownload(_ entry: DownloadEntry, fromBeginning: Bool = false) {
        guard let resource = DonbyDownloadManager.shared.offlinePlayableResource(for: entry) else {
            showToast(L10n.t("app.playback.toast.010", "离线文件尚未下载完成或已损坏"), icon: "exclamationmark.triangle.fill", isError: true)
            return
        }
        let targetItem = entry.hydratedItemSnapshot
        let targetServer = resolvedOwningServer(
            for: targetItem,
            preferredServerId: entry.serverId,
            offlineServerId: entry.serverId,
            allowUnrelatedActiveFallback: false
        ) ?? EmbyServerConfig(name: entry.serverName, host: "", username: "")
        var queue: [EmbyItem] = [targetItem]
        if targetItem.isEpisode {
            var seenIds = Set<String>()
            let siblingEps = DonbyDownloadManager.shared.entries.compactMap { candidate -> EmbyItem? in
                guard candidate.status == .completed,
                      candidate.serverId == entry.serverId,
                      !DonbyDownloadManager.shared.isBackingFileMissing(for: candidate) else {
                    return nil
                }
                let snap = candidate.hydratedItemSnapshot
                let matchesSeries: Bool = {
                    if let sid = targetItem.seriesId, !sid.isEmpty, snap.seriesId == sid { return true }
                    if let sName = targetItem.seriesName, !sName.isEmpty, snap.seriesName == sName { return true }
                    return false
                }()
                guard matchesSeries, seenIds.insert(snap.id).inserted else { return nil }
                return snap
            }.sorted { a, b in
                let sA = a.parentIndexNumber ?? 1
                let sB = b.parentIndexNumber ?? 1
                let rankA = (sA == 0 ? Int.max : sA)
                let rankB = (sB == 0 ? Int.max : sB)
                if rankA != rankB { return rankA < rankB }
                let idxA = a.indexNumber ?? Int.max
                let idxB = b.indexNumber ?? Int.max
                if idxA != idxB { return idxA < idxB }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            if !siblingEps.isEmpty {
                queue = siblingEps
            }
        }
        launchOfflinePlayback(
            targetItem: targetItem,
            episodesQueue: queue,
            server: targetServer,
            resource: resource,
            fromBeginning: fromBeginning
        )
    }

    public func playOfflineMediaItem(_ item: EmbyItem, in group: OfflineLibraryGroup, fromBeginning: Bool = false) {
        let allSeriesEpisodes = group.sortedSeasonNumbers.flatMap { group.episodesBySeason[$0] ?? [] }
        let targetItem: EmbyItem
        if item.isSeries {
            guard let picked = allSeriesEpisodes.first(where: { !isItemWatchedOfflineOrLocal($0) }) ?? allSeriesEpisodes.first else {
                showToast(L10n.t("app.playback.toast.011", "该离线剧集暂无可播放剧集"), icon: "exclamationmark.triangle.fill", isError: true)
                return
            }
            targetItem = picked
        } else {
            targetItem = item
        }
        guard let resource = DonbyDownloadManager.shared.offlinePlayableResource(forOfflineItem: targetItem, serverId: group.serverId) else {
            showToast(L10n.t("app.playback.toast.012", "离线文件不存在或已被移动"), icon: "exclamationmark.triangle.fill", isError: true)
            return
        }
        let targetServer = resolvedOwningServer(
            for: targetItem,
            preferredServerId: group.serverId,
            offlineServerId: group.serverId,
            allowUnrelatedActiveFallback: false
        ) ?? EmbyServerConfig(name: group.serverName, host: "", username: "")
        let queue = group.isSeries ? allSeriesEpisodes : [targetItem]
        launchOfflinePlayback(
            targetItem: targetItem,
            episodesQueue: queue,
            server: targetServer,
            resource: resource,
            fromBeginning: fromBeginning
        )
    }

    // MARK: - Subtitle Track Memory (Per-Item, Per-Series & Global Preferred)

    private func subtitleScopeKeys(serverId: UUID, item: EmbyItem) -> (itemKey: String, seriesKey: String?) {
        let srvPart = serverId.uuidString
        let itemKey = "\(srvPart)|item:\(item.id)"
        let seriesKey: String? = {
            if let sid = item.seriesId, !sid.isEmpty {
                return "\(srvPart)|series:\(sid)"
            }
            if item.isSeries {
                return "\(srvPart)|series:\(item.id)"
            }
            if let sName = item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines), !sName.isEmpty {
                return "\(srvPart)|seriesName:\(sName.lowercased())"
            }
            return nil
        }()
        return (itemKey, seriesKey)
    }

    public func resolvedScopedPrimarySubtitleMemory(serverId: UUID, item: EmbyItem) -> SubtitleTrackPreference? {
        guard rememberSubtitleSelection else { return nil }
        let keys = subtitleScopeKeys(serverId: serverId, item: item)
        if let exact = subtitleMemoryByScope[keys.itemKey]?.primary {
            return exact
        }
        if let sKey = keys.seriesKey, let seriesPref = subtitleMemoryByScope[sKey]?.primary {
            // Avoid applying another episode's local external file path to sibling episodes
            var copy = seriesPref
            copy.localFilePath = nil
            return copy
        }
        return nil
    }

    public func resolvedGlobalPrimarySubtitleFallback() -> SubtitleTrackPreference? {
        guard rememberSubtitleSelection, let global = globalPreferredSubtitle else { return nil }
        var copy = global
        copy.localFilePath = nil
        copy.embyStreamIndex = nil
        return copy
    }

    public func resolvedPrimarySubtitleMemory(serverId: UUID, item: EmbyItem) -> SubtitleTrackPreference? {
        if let scoped = resolvedScopedPrimarySubtitleMemory(serverId: serverId, item: item) {
            return scoped
        }
        return resolvedGlobalPrimarySubtitleFallback()
    }

    public func resolvedSecondarySubtitleMemory(serverId: UUID, item: EmbyItem) -> SubtitleTrackPreference? {
        guard rememberSubtitleSelection else { return nil }
        let keys = subtitleScopeKeys(serverId: serverId, item: item)
        if let exact = subtitleMemoryByScope[keys.itemKey]?.secondary {
            return exact
        }
        if let sKey = keys.seriesKey, let seriesPref = subtitleMemoryByScope[sKey]?.secondary {
            var copy = seriesPref
            copy.localFilePath = nil
            return copy
        }
        if let global = globalPreferredSecondarySubtitle {
            var copy = global
            copy.localFilePath = nil
            copy.embyStreamIndex = nil
            return copy
        }
        return nil
    }

    public func resolvedScopedSecondarySubtitleMemory(serverId: UUID, item: EmbyItem) -> SubtitleTrackPreference? {
        guard rememberSubtitleSelection else { return nil }
        let keys = subtitleScopeKeys(serverId: serverId, item: item)
        if let exact = subtitleMemoryByScope[keys.itemKey]?.secondary {
            return exact
        }
        if let sKey = keys.seriesKey, let seriesPref = subtitleMemoryByScope[sKey]?.secondary {
            var copy = seriesPref
            copy.localFilePath = nil
            return copy
        }
        return nil
    }

    public func recordPrimarySubtitleChoice(
        serverId: UUID,
        item: EmbyItem,
        preference: SubtitleTrackPreference,
        updateGlobal: Bool = true
    ) {
        guard rememberSubtitleSelection else { return }
        let keys = subtitleScopeKeys(serverId: serverId, item: item)
        var itemMem = subtitleMemoryByScope[keys.itemKey] ?? SeriesSubtitleMemory()
        itemMem.primary = preference
        itemMem.updatedAt = Date()
        subtitleMemoryByScope[keys.itemKey] = itemMem

        if let sKey = keys.seriesKey {
            var seriesMem = subtitleMemoryByScope[sKey] ?? SeriesSubtitleMemory()
            var seriesPref = preference
            seriesPref.localFilePath = nil
            seriesMem.primary = seriesPref
            seriesMem.updatedAt = Date()
            subtitleMemoryByScope[sKey] = seriesMem
        }

        if updateGlobal && !preference.isDisabled && preference.localFilePath == nil {
            var globalPref = preference
            globalPref.embyStreamIndex = nil
            globalPreferredSubtitle = globalPref
        }
    }

    public func recordSecondarySubtitleChoice(
        serverId: UUID,
        item: EmbyItem,
        preference: SubtitleTrackPreference,
        updateGlobal: Bool = true
    ) {
        guard rememberSubtitleSelection else { return }
        let keys = subtitleScopeKeys(serverId: serverId, item: item)
        var itemMem = subtitleMemoryByScope[keys.itemKey] ?? SeriesSubtitleMemory()
        itemMem.secondary = preference
        itemMem.updatedAt = Date()
        subtitleMemoryByScope[keys.itemKey] = itemMem

        if let sKey = keys.seriesKey {
            var seriesMem = subtitleMemoryByScope[sKey] ?? SeriesSubtitleMemory()
            var seriesPref = preference
            seriesPref.localFilePath = nil
            seriesMem.secondary = seriesPref
            seriesMem.updatedAt = Date()
            subtitleMemoryByScope[sKey] = seriesMem
        }

        if updateGlobal && preference.localFilePath == nil {
            var globalPref = preference
            globalPref.embyStreamIndex = nil
            globalPreferredSecondarySubtitle = globalPref
        }
    }

    public func resolvedOriginalTitle(for item: EmbyItem) -> String? {
        if let direct = item.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
            return direct
        }
        let targetSeriesId = item.seriesId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetSeriesName = item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (targetSeriesId?.isEmpty == false) || (targetSeriesName?.isEmpty == false) else { return nil }

        func match(in list: [EmbyItem]) -> String? {
            if let sId = targetSeriesId, !sId.isEmpty {
                if let found = list.first(where: { ($0.id == sId || $0.seriesId == sId) && ($0.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }) {
                    return found.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if let sName = targetSeriesName, !sName.isEmpty {
                if let found = list.first(where: { ($0.name == sName || $0.seriesName == sName) && ($0.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }) {
                    return found.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return nil
        }

        if let m = match(in: carouselItems) { return m }
        for shelf in cachedHomeShelves {
            if let m = match(in: shelf.items) { return m }
        }
        if let m = match(in: resumeItems) { return m }
        if let m = match(in: nextUpItems) { return m }
        return nil
    }

    // MARK: - Per-Season Skip Preferences

    public func seasonSkipKey(serverId: UUID, item: EmbyItem) -> String {
        let seriesPart = item.seriesId ?? item.id
        let seasonPart = item.seasonId ?? "s\(item.parentIndexNumber ?? 0)"
        return "\(serverId.uuidString)|\(seriesPart)|\(seasonPart)"
    }

    public func effectiveSkipPreference(serverId: UUID, item: EmbyItem) -> SeasonSkipPreference {
        let key = seasonSkipKey(serverId: serverId, item: item)
        if let saved = seasonSkipPreferences[key] {
            return saved
        }
        return SeasonSkipPreference(
            introSeconds: Double(opSeconds),
            outroSeconds: Double(edSeconds),
            mode: autoSkipIntroOutro ? .automatic : .manual
        )
    }

    public func updateSeasonSkipPreference(serverId: UUID, item: EmbyItem, mutate: (inout SeasonSkipPreference) -> Void) {
        let key = seasonSkipKey(serverId: serverId, item: item)
        var pref = effectiveSkipPreference(serverId: serverId, item: item)
        mutate(&pref)
        seasonSkipPreferences[key] = pref
    }
}
