import Foundation
import DonbyCore
import DonbyKernelC

// MARK: - Native Assembler, Materialization, Reconciliation, Batch Operations & Migration

final class DownloadAssemblerBox: @unchecked Sendable {
    private let lock = NSLock()
    private let ptr: OpaquePointer
    private let store: TieredAssetChunkStore
    private let workerId: Int
    private let bound: ActiveSegmentBound
    private let monitor: WorkerTransferMonitor
    private let speedMeter: SlidingWindowSpeedMeter
    private let byteCounter: LiveDownloadByteCounter
    private var currentChunkIdx: Int
    private var hitDynamicBound = false

    init?(
        store: TieredAssetChunkStore,
        startChunk: Int,
        bound: ActiveSegmentBound,
        workerId: Int,
        monitor: WorkerTransferMonitor,
        speedMeter: SlidingWindowSpeedMeter,
        byteCounter: LiveDownloadByteCounter
    ) {
        guard let rawStore = store.rawStore,
              let p = dk_net_assembler_create(rawStore, Int32(startChunk), Int32(bound.currentEnd())) else {
            return nil
        }
        self.ptr = p
        self.store = store
        self.workerId = workerId
        self.bound = bound
        self.monitor = monitor
        self.speedMeter = speedMeter
        self.byteCounter = byteCounter
        self.currentChunkIdx = startChunk
    }

    deinit { dk_net_assembler_destroy(ptr) }

    func ingest(_ raw: UnsafeRawBufferPointer) -> Bool {
        guard !raw.isEmpty, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        monitor.recordBytes(raw.count, at: now)
        speedMeter.recordBytes(raw.count, at: now)
        byteCounter.addInFlight(workerId: workerId, delta: raw.count)

        lock.lock()
        dk_net_assembler_update_end(ptr, Int32(bound.currentEnd()))
        let keepInRam = (store.activeReaderCount > 0 || currentChunkIdx < 4)
        var committedChunks: Int32 = 0
        var committedBytes: Int64 = 0
        var hitEnd = false
        dk_net_assembler_ingest(ptr, base, Int32(raw.count), keepInRam, &committedChunks, &committedBytes, &hitEnd)
        let prevChunk = currentChunkIdx
        if committedChunks > 0 {
            currentChunkIdx += Int(committedChunks)
            bound.advanceCurrent(to: currentChunkIdx)
            byteCounter.commitChunk(workerId: workerId, bytes: Int(committedBytes))
        }
        if hitEnd { hitDynamicBound = true }
        let shouldContinue = !hitDynamicBound
        lock.unlock()

        if committedChunks > 0 {
            for idx in prevChunk..<(prevChunk + Int(committedChunks)) {
                store.recordChunkCompletedFromNative(index: idx)
            }
        }
        let companionCapBps = dk_net_get_download_companion_rate_limit_bps()
        if companionCapBps == 0 {
            Thread.sleep(forTimeInterval: 0.05)
        } else if companionCapBps > 0 {
            let delaySec = min(0.15, Double(raw.count) / Double(companionCapBps))
            if delaySec > 0.001 { Thread.sleep(forTimeInterval: delaySec) }
        }
        return shouldContinue
    }

    func finish() -> Int {
        lock.lock()
        let keepInRam = (store.activeReaderCount > 0 || currentChunkIdx < 4)
        var committedChunks: Int32 = 0
        var committedBytes: Int64 = 0
        dk_net_assembler_finish(ptr, keepInRam, &committedChunks, &committedBytes)
        let prevChunk = currentChunkIdx
        if committedChunks > 0 {
            currentChunkIdx += Int(committedChunks)
            bound.advanceCurrent(to: currentChunkIdx)
            byteCounter.commitChunk(workerId: workerId, bytes: Int(committedBytes))
        }
        let endChunk = currentChunkIdx
        lock.unlock()

        if committedChunks > 0 {
            for idx in prevChunk..<(prevChunk + Int(committedChunks)) { store.recordChunkCompletedFromNative(index: idx) }
        }
        return endChunk
    }
}

extension DonbyDownloadManager {
    @discardableResult
    nonisolated static func materializeAndCleanupIfIdle(
        store: TieredAssetChunkStore,
        assetKey: String,
        destinationURL: URL,
        expectedSize: Int64
    ) -> Bool {
        let res = materializeCompletedVideoFile(store: store, destinationURL: destinationURL, expectedSize: expectedSize)
        if res.success {
            if !res.keptCacheForActiveReader {
                DonbyTurboCacheEngine.shared.removeAsset(assetKey: assetKey, forceIncludePinned: true)
            } else {
                // Already copied to ~/Movies/Donby; unpin so this cache copy never becomes a permanent orphan
                // once the active player reader closes.
                store.setPinned(false)
            }
        }
        return res.success
    }

    nonisolated static func materializeFileAtomically(
        from src: URL, to destinationURL: URL, copyInsteadOfMove: Bool, expectedSize: Int64
    ) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let actualSize = (try fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value ?? -1
        if expectedSize > 0 && actualSize < expectedSize {
            throw NSError(domain: "DonbyDownloadManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Downloaded file shorter than expected (\(actualSize) < \(expectedSize))"])
        }
        let stagingURL = copyInsteadOfMove ? dir.appendingPathComponent(".donby-tmp-\(UUID().uuidString)") : src
        if copyInsteadOfMove { try fm.copyItem(at: src, to: stagingURL) }
        defer { if copyInsteadOfMove && fm.fileExists(atPath: stagingURL.path) { try? fm.removeItem(at: stagingURL) } }
        if expectedSize > 0 && actualSize > expectedSize {
            let handle = try FileHandle(forUpdating: stagingURL)
            try handle.truncate(atOffset: UInt64(expectedSize))
            try handle.close()
        }
        if fm.fileExists(atPath: destinationURL.path) { _ = try fm.replaceItemAt(destinationURL, withItemAt: stagingURL) }
        else { try fm.moveItem(at: stagingURL, to: destinationURL) }
    }

    nonisolated private static func materializeCompletedVideoFile(
        store: TieredAssetChunkStore,
        destinationURL: URL,
        expectedSize: Int64
    ) -> (success: Bool, keptCacheForActiveReader: Bool) {
        let fm = FileManager.default
        guard expectedSize > 0, store.verifyDiskCoverageForMaterialization(expectedSize: expectedSize) else {
            return (false, false)
        }
        store.prepareContiguousMediaBinForMaterialization()
        let src = store.dataFileURL
        guard fm.fileExists(atPath: src.path) else {
            return (false, false)
        }
        let hasActiveReaders = store.activeReaderCount > 0
        if !hasActiveReaders { store.closeFileHandles() } else { store.flushMeta() }
        do {
            try materializeFileAtomically(from: src, to: destinationURL, copyInsteadOfMove: hasActiveReaders, expectedSize: expectedSize)
            return (true, hasActiveReaders)
        } catch {
            return (false, hasActiveReaders)
        }
    }

    func downloadMetadataAndArtwork(
        assetKey: String,
        removalEpoch: UInt64,
        server: EmbyServerConfig,
        item: EmbyItem,
        seriesItem: EmbyItem?,
        mediaSource: MediaSourceInfo,
        layout: OfflineLibraryPaths,
        headers: [String: String],
        itemArtworkURLs: (poster: URL?, backdrop: URL?, thumb: URL?, logo: URL?, seasonPoster: URL?),
        seriesArtworkURLs: (poster: URL?, backdrop: URL?, logo: URL?)
    ) async {
        func canWrite() -> Bool {
            !Task.isCancelled && isAssetActiveForWrites(assetKey: assetKey, removalEpoch: removalEpoch)
        }
        func fetchAndWriteArtwork(_ url: URL?, to fileURL: URL) async {
            guard let url, canWrite(), !FileManager.default.fileExists(atPath: fileURL.path) else { return }
            if url.isFileURL {
                if let data = try? Data(contentsOf: url), data.count > 128, canWrite() {
                    try? data.write(to: fileURL, options: .atomic)
                }
                return
            }
            let req = EmbyClient.shared.makeImageRequest(url: url, server: server)
            if let (data, resp) = try? await CrossHostAuthRedirectPolicy.redirectSafeSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               data.count > 128,
               canWrite() {
                try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: fileURL, options: .atomic)
            }
        }
        guard canWrite() else { return }
        if let seriesMetaURL = layout.seriesMetadataFileURL {
            if seriesItem != nil || !FileManager.default.fileExists(atPath: seriesMetaURL.path) {
                let resolvedSeries = seriesItem ?? EmbyItem(
                    id: item.seriesId ?? item.id,
                    name: item.seriesName ?? L10n.t("download.series.untitled", "未命名剧集"),
                    serverId: server.id.uuidString,
                    type: "Series",
                    overview: item.overview,
                    genres: item.genres,
                    communityRating: item.communityRating,
                    productionYear: item.productionYear,
                    people: item.people
                )
                let seriesSidecar = OfflineSeriesSidecar(serverId: server.id, serverName: server.name, seriesItem: resolvedSeries)
                if canWrite(), let encoded = try? JSONEncoder().encode(seriesSidecar) {
                    try? encoded.write(to: seriesMetaURL, options: .atomic)
                }
            }
            await fetchAndWriteArtwork(seriesArtworkURLs.poster ?? itemArtworkURLs.poster, to: layout.primaryPosterFileURL)
            await fetchAndWriteArtwork(seriesArtworkURLs.backdrop ?? itemArtworkURLs.backdrop, to: layout.backdropFileURL)
            await fetchAndWriteArtwork(seriesArtworkURLs.logo ?? itemArtworkURLs.logo, to: layout.clearLogoFileURL)
            if let seasonPosterURL = layout.seasonPosterFileURL {
                await fetchAndWriteArtwork(itemArtworkURLs.seasonPoster ?? seriesArtworkURLs.poster, to: seasonPosterURL)
            }
        } else {
            await fetchAndWriteArtwork(itemArtworkURLs.poster, to: layout.primaryPosterFileURL)
            await fetchAndWriteArtwork(itemArtworkURLs.backdrop, to: layout.backdropFileURL)
            await fetchAndWriteArtwork(itemArtworkURLs.logo, to: layout.clearLogoFileURL)
        }
        await fetchAndWriteArtwork(itemArtworkURLs.thumb ?? itemArtworkURLs.backdrop ?? itemArtworkURLs.poster, to: layout.thumbFileURL)
        guard canWrite() else { return }
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
            assetKey: assetKey,
            server: server,
            item: item,
            mediaSource: mediaSource,
            layout: layout,
            subtitles: entry(for: assetKey)?.offlineSubtitles ?? []
        )
    }

    func downloadExternalSubtitles(
        assetKey: String,
        removalEpoch: UInt64,
        subtitles: [SubtitleResourceItem],
        headers: [String: String],
        layout: OfflineLibraryPaths,
        server: EmbyServerConfig,
        item: EmbyItem,
        mediaSource: MediaSourceInfo
    ) async {
        guard !subtitles.isEmpty else { return }
        let subDir = layout.itemFolderURL
        let videoStem = layout.videoFileURL.deletingPathExtension().lastPathComponent

        let serverHost = URL(string: server.activeBaseURL)?.host?.lowercased()
        let session = CrossHostAuthRedirectPolicy.redirectSafeSession
        var savedSubs: [OfflineSubtitleAsset] = []
        for (ord, sub) in subtitles.enumerated() {
            if Task.isCancelled || !isAssetActiveForWrites(assetKey: assetKey, removalEpoch: removalEpoch) { return }
            let dlURL = DownloadEntry.derivePreferredDownloadURL(from: sub.url)
            var req = URLRequest(url: dlURL, timeoutInterval: 15)
            for (k, v) in CrossHostAuthRedirectPolicy.hostScopedHeaders(headers, for: dlURL, serverHost: serverHost) { req.setValue(v, forHTTPHeaderField: k) }
            var fetchedData: Data?
            if let (d, r) = try? await session.data(for: req),
               let http = r as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               !d.isEmpty {
                fetchedData = d
            } else if dlURL != sub.url {
                var fbReq = URLRequest(url: sub.url, timeoutInterval: 15)
                for (k, v) in CrossHostAuthRedirectPolicy.hostScopedHeaders(headers, for: sub.url, serverHost: serverHost) { fbReq.setValue(v, forHTTPHeaderField: k) }
                if let (d, _) = try? await session.data(for: fbReq), !d.isEmpty {
                    fetchedData = d
                }
            }
            guard let data = fetchedData else { continue }
            guard !Task.isCancelled && isAssetActiveForWrites(assetKey: assetKey, removalEpoch: removalEpoch) else { return }
            try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let ext = sub.url.pathExtension.isEmpty ? (sub.codec?.lowercased() == "ass" ? "ass" : "srt") : sub.url.pathExtension
            let cleanLabel = DonbyOfflineLibraryStorage.sanitizeFileName(sub.name, fallback: "sub\(ord)")
            let fileName = "\(videoStem).\(ord + 1).\(cleanLabel).\(ext)"
            try? data.write(to: subDir.appendingPathComponent(fileName), options: .atomic)
            savedSubs.append(OfflineSubtitleAsset(name: sub.name, localFileName: fileName, streamIndex: sub.streamIndex, codec: sub.codec, language: sub.language, isExternal: sub.isExternal))
        }

        guard !savedSubs.isEmpty,
              !Task.isCancelled,
              isAssetActiveForWrites(assetKey: assetKey, removalEpoch: removalEpoch),
              let idx = entries.firstIndex(where: { $0.assetKey == assetKey }) else {
            return
        }
        entries[idx].offlineSubtitles = savedSubs
        saveToDisk()
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
            assetKey: assetKey,
            server: server,
            item: item,
            mediaSource: mediaSource,
            layout: layout,
            subtitles: savedSubs
        )
    }

    func cleanupOfflineMediaFiles(for entry: DownloadEntry) {
        guard let videoPath = entry.localVideoFilePath else { return }
        DonbyOfflineLibraryStorage.cleanupDiskFilesForVideo(
            videoURL: URL(fileURLWithPath: videoPath),
            explicitSubtitles: entry.offlineSubtitles,
            seriesFolder: entry.localSeriesFolderPath.map { URL(fileURLWithPath: $0) }
        )
    }

    public func offlinePlayableResource(forOfflineItem item: EmbyItem, serverId: UUID?) -> ResolvedPlaybackResource? {
        if let entry = completedEntry(for: item.id, serverId: serverId) ?? completedEntry(for: item.id),
           let res = offlinePlayableResource(for: entry) {
            return res
        }
        guard let source = item.mediaSources?.first,
              let path = source.path,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        let videoURL = URL(fileURLWithPath: path)
        let itemDir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let sidecarURL = itemDir.appendingPathComponent("\(stem).meta.json")
        var resolvedSubs: [SubtitleResourceItem] = []
        if let data = try? Data(contentsOf: sidecarURL),
           let sidecar = try? JSONDecoder().decode(OfflineEpisodeOrMovieSidecar.self, from: data) {
            for sub in sidecar.subtitles {
                let candidate = itemDir.appendingPathComponent(sub.localFileName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    resolvedSubs.append(SubtitleResourceItem(
                        name: sub.name,
                        url: candidate,
                        streamIndex: sub.streamIndex,
                        codec: sub.codec,
                        language: sub.language,
                        isExternal: sub.isExternal
                    ))
                }
            }
        }
        return ResolvedPlaybackResource(
            streamURL: videoURL,
            headers: [:],
            playSessionId: "offline-\(item.id)",
            mediaSource: source,
            subtitleURLs: resolvedSubs,
            isDirectStream: true,
            routeNote: "离线媒体库 (~/Movies/Donby)"
        )
    }

    nonisolated private static func scanPlayableBackingAndPruneOrphans(
        snapshot: [DownloadEntry],
        activeProtectedDirs: Set<String>
    ) -> ([String: (localPath: String?, exists: Bool)], Set<String>) {
        let fm = FileManager.default
        var backing: [String: (localPath: String?, exists: Bool)] = [:]
        var missing = Set<String>()
        for entry in snapshot where entry.status == .completed {
            let localExists = entry.localVideoFilePath.map { fm.fileExists(atPath: $0) } ?? false
            let exists = localExists || DonbyTurboCacheEngine.shared.hasPlayableCacheBacking(assetKey: entry.assetKey)
            backing[entry.assetKey] = (localPath: entry.localVideoFilePath, exists: exists)
            if !exists { missing.insert(entry.assetKey) }
        }
        let root = DonbyOfflineLibraryStorage.moviesDonbyRootURL
        let decoder = JSONDecoder()
        var orphans: [(URL, URL, OfflineEpisodeOrMovieSidecar)] = []
        if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator where fileURL.lastPathComponent.hasSuffix(".meta.json") {
                let itemDir = fileURL.deletingLastPathComponent()
                if activeProtectedDirs.contains(itemDir.standardizedFileURL.path) { continue }
                guard let data = try? Data(contentsOf: fileURL),
                      let sidecar = try? decoder.decode(OfflineEpisodeOrMovieSidecar.self, from: data) else { continue }
                if !fm.fileExists(atPath: itemDir.appendingPathComponent(sidecar.videoFileName).path) {
                    orphans.append((fileURL, itemDir, sidecar))
                }
            }
        }
        for (sidecarURL, itemDir, sidecar) in orphans {
            let stem = URL(fileURLWithPath: sidecar.videoFileName).deletingPathExtension().lastPathComponent
            try? fm.removeItem(at: sidecarURL)
            try? fm.removeItem(at: itemDir.appendingPathComponent("\(stem)-thumb.jpg"))
            for sub in sidecar.subtitles { try? fm.removeItem(at: itemDir.appendingPathComponent(sub.localFileName)) }
            let parentDir = itemDir.deletingLastPathComponent()
            let seriesCandidate = (parentDir.standardizedFileURL.path != root.standardizedFileURL.path) ? parentDir : nil
            if !activeProtectedDirs.contains(itemDir.standardizedFileURL.path),
               seriesCandidate.map({ !activeProtectedDirs.contains($0.standardizedFileURL.path) }) ?? true {
                DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: itemDir, seriesFolder: seriesCandidate)
            }
        }
        return (backing, missing)
    }

    public func reconcilePlayableFilesAsync() async {
        let snapshot = entries
        var activeProtectedDirs = Set<String>()
        for entry in snapshot where entry.status == .queued || entry.status == .downloading || entry.status == .paused {
            if let f = entry.localFolderPath { activeProtectedDirs.insert(URL(fileURLWithPath: f).standardizedFileURL.path) }
            if let sf = entry.localSeriesFolderPath { activeProtectedDirs.insert(URL(fileURLWithPath: sf).standardizedFileURL.path) }
        }
        let result = await Task.detached(priority: .utility) {
            Self.scanPlayableBackingAndPruneOrphans(snapshot: snapshot, activeProtectedDirs: activeProtectedDirs)
        }.value

        let validCompletedKeys = Set(entries.filter { $0.status == .completed }.map(\.assetKey))
        for (key, value) in result.0 where validCompletedKeys.contains(key) {
            playableBackingFileCache[key] = value
        }
        let filteredMissing = result.1.intersection(validCompletedKeys)
        if missingLocalFileAssetKeys != filteredMissing {
            missingLocalFileAssetKeys = filteredMissing
        }
        rebuildStatusIndex(forceFileCheck: false)
    }

    private func purgeEntries(_ matched: [DownloadEntry], deleteFiles: Bool) {
        guard !matched.isEmpty else { return }
        var keys = Set<String>()
        for entry in matched {
            let key = entry.assetKey
            keys.insert(key)
            yieldedForPlaybackAssetKeys.remove(key)
            missingLocalFileAssetKeys.remove(key)
            removedAssetKeys.insert(key)
            _ = bumpWorkerEpoch(for: key)
            _ = bumpRemovalEpoch(for: key)
            workerTasks[key]?.cancel()
            workerTasks.removeValue(forKey: key)
            auxTasks[key]?.cancel()
            auxTasks.removeValue(forKey: key)
            if deleteFiles {
                DonbyTurboCacheEngine.shared.removeAsset(assetKey: key, forceIncludePinned: true)
                cleanupOfflineMediaFiles(for: entry)
            } else {
                DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key)?.setPinned(false)
                let hasVideo = entry.localVideoFilePath.map { FileManager.default.fileExists(atPath: $0) } ?? false
                if !hasVideo {
                    cleanupOfflineMediaFiles(for: entry)
                }
            }
        }
        entries.removeAll { keys.contains($0.assetKey) }
    }

    public func pauseAllDownloads() {
        var didChange = false
        for idx in entries.indices where entries[idx].status == .downloading || entries[idx].status == .queued {
            let key = entries[idx].assetKey
            yieldedForPlaybackAssetKeys.remove(key)
            _ = bumpWorkerEpoch(for: key)
            workerTasks[key]?.cancel()
            workerTasks.removeValue(forKey: key)
            if let store = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key) {
                let persisted = store.cachedBytesFast()
                if persisted > 0 { entries[idx].downloadedBytes = max(entries[idx].downloadedBytes, persisted) }
            }
            entries[idx].status = .paused
            entries[idx].speedMBs = 0.0
            didChange = true
        }
        if didChange { saveToDisk(); syncDownloadActivityAssertion() }
    }

    public func resumeAllDownloads(connectionBudgetResolver: (UUID) -> Int) {
        var didChange = false
        for idx in entries.indices where entries[idx].status == .paused {
            entries[idx].status = .queued
            entries[idx].errorMessage = nil
            entries[idx].isHiddenFromQueue = false
            connectionBudgetByAssetKey[entries[idx].assetKey] = max(1, min(8, connectionBudgetResolver(entries[idx].serverId)))
            didChange = true
        }
        if didChange { saveToDisk(); scheduleQueue() }
    }

    public func retryAllFailedDownloads(connectionBudgetResolver: (UUID) -> Int) {
        var didChange = false
        for idx in entries.indices where entries[idx].status == .failed {
            entries[idx].status = .queued
            entries[idx].errorMessage = nil
            entries[idx].isHiddenFromQueue = false
            connectionBudgetByAssetKey[entries[idx].assetKey] = max(1, min(8, connectionBudgetResolver(entries[idx].serverId)))
            didChange = true
        }
        if didChange { saveToDisk(); scheduleQueue() }
    }

    public func clearCompletedDownloads(deleteFiles: Bool = false) {
        let completedEntries = entries.filter { $0.status == .completed }
        guard !completedEntries.isEmpty else { return }
        if deleteFiles {
            purgeEntries(completedEntries, deleteFiles: true)
            saveToDisk()
            scheduleQueue()
            return
        }
        var missingEntries: [DownloadEntry] = []
        var didHide = false
        for idx in entries.indices where entries[idx].status == .completed {
            if !hasPlayableBackingFile(for: entries[idx]) {
                missingEntries.append(entries[idx])
            } else if !entries[idx].isHiddenFromQueue {
                entries[idx].isHiddenFromQueue = true
                didHide = true
            }
        }
        if !missingEntries.isEmpty { purgeEntries(missingEntries, deleteFiles: false) }
        if didHide || !missingEntries.isEmpty { saveToDisk() }
    }

    public func clearFailedDownloads() {
        let failedEntries = entries.filter { $0.status == .failed }
        guard !failedEntries.isEmpty else { return }
        purgeEntries(failedEntries, deleteFiles: false)
        saveToDisk()
    }

    public func removeOfflineGroup(_ group: OfflineLibraryGroup) {
        guard let serverId = group.serverId else { return }
        let episodes = group.episodesBySeason.values.flatMap { $0 }
        let epKeys = Set(episodes.compactMap { ep -> String? in
            guard let srcId = ep.mediaSources?.first?.id, !srcId.isEmpty else { return nil }
            return "\(ep.id)|\(srcId)"
        })
        let epPaths = Set(episodes.compactMap { $0.mediaSources?.first?.path.map { URL(fileURLWithPath: $0).standardizedFileURL.path } })
        let groupSrcId = group.displayItem.mediaSources?.first?.id
        let matched = entries.filter { entry in
            guard entry.serverId == serverId else { return false }
            if let vp = entry.localVideoFilePath, epPaths.contains(URL(fileURLWithPath: vp).standardizedFileURL.path) { return true }
            if epKeys.contains("\(entry.itemId)|\(entry.mediaSourceId)") { return true }
            if !group.isSeries, entry.itemId == group.displayItem.id, groupSrcId == nil || entry.mediaSourceId == groupSrcId { return true }
            return group.isSeries && entry.itemSnapshot.seriesId == group.displayItem.id
        }
        purgeEntries(matched, deleteFiles: true)
        DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: group.folderURL, seriesFolder: nil)
        saveToDisk()
        scheduleQueue()
    }

    public func removeOfflineEpisode(_ episode: EmbyItem, in group: OfflineLibraryGroup) {
        guard let serverId = group.serverId else { return }
        let epSourceId = episode.mediaSources?.first?.id
        let epVideoPath = episode.mediaSources?.first?.path.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let matched = entries.filter { entry in
            guard entry.serverId == serverId, entry.itemId == episode.id else { return false }
            if let epSourceId, !epSourceId.isEmpty, entry.mediaSourceId != epSourceId { return false }
            if let epVideoPath, let vp = entry.localVideoFilePath, URL(fileURLWithPath: vp).standardizedFileURL.path != epVideoPath { return false }
            return true
        }
        purgeEntries(matched, deleteFiles: true)
        if matched.isEmpty, let rawPath = episode.mediaSources?.first?.path, FileManager.default.fileExists(atPath: rawPath) {
            let vURL = URL(fileURLWithPath: rawPath), stem = vURL.deletingPathExtension().lastPathComponent
            let metaURL = vURL.deletingLastPathComponent().appendingPathComponent("\(stem).meta.json")
            if let d = try? Data(contentsOf: metaURL), let sc = try? JSONDecoder().decode(OfflineEpisodeOrMovieSidecar.self, from: d),
               sc.serverId == serverId, sc.item.id == episode.id, (epSourceId == nil || sc.mediaSource.id == epSourceId) {
                DonbyOfflineLibraryStorage.cleanupDiskFilesForVideo(videoURL: vURL, explicitSubtitles: [], seriesFolder: group.folderURL)
            }
        }
        saveToDisk()
        scheduleQueue()
    }

    /// Migrates previously completed downloads from cache bins (`ChunkStore`) or legacy split folders
    /// into the unified `~/Movies/Donby` hierarchy along with artwork, subtitles, and metadata sidecars.
    public func migrateLegacyCompletedDownloads(servers: [EmbyServerConfig]) async {
        DonbyOfflineLibraryStorage.ensureRootDirectories()
        let fm = FileManager.default
        var didMutate = false

        let snapshotEntries = entries
        for entry in snapshotEntries where entry.status == .completed {
            let server = servers.first(where: { $0.id == entry.serverId })
            let fallbackServer = server ?? EmbyServerConfig(
                id: entry.serverId,
                name: entry.serverName,
                host: "",
                username: ""
            )

            var resolvedSeries: EmbyItem? = nil
            if entry.itemSnapshot.isEpisode, let sid = entry.itemSnapshot.seriesId, !sid.isEmpty {
                if let existingSeriesFolder = entry.localSeriesFolderPath {
                    let sMeta = URL(fileURLWithPath: existingSeriesFolder).appendingPathComponent("donby.series.json")
                    if let d = try? Data(contentsOf: sMeta),
                       let decoded = try? JSONDecoder().decode(OfflineSeriesSidecar.self, from: d) {
                        resolvedSeries = decoded.seriesItem
                    }
                }
                if resolvedSeries == nil, let server {
                    if let extProvider = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
                        resolvedSeries = try? await extProvider.fetchItemDetail(
                            server: server,
                            item: EmbyItem(
                                id: sid,
                                name: entry.itemSnapshot.seriesName ?? "",
                                type: "Series",
                                uhdMediaType: "tv"
                            )
                        )
                    } else if !(server.type == .uhdNative && DonbyMediaServiceRegistry.shared.isRegistered(.uhdNative)) {
                        resolvedSeries = try? await EmbyClient.shared.fetchItemDetail(server: server, itemId: sid)
                    }
                }
            }

            let streamURL = URL(string: entry.streamURLString)
                ?? URL(fileURLWithPath: entry.localVideoFilePath ?? "/tmp/video.mkv")
            let layout = DonbyOfflineLibraryStorage.makeLayoutPaths(
                item: entry.itemSnapshot,
                seriesItem: resolvedSeries,
                mediaSource: entry.mediaSourceSnapshot,
                streamURL: streamURL
            )

            var hasVideoOnDisk = fm.fileExists(atPath: layout.videoFileURL.path)

            if !hasVideoOnDisk, let oldPath = entry.localVideoFilePath, fm.fileExists(atPath: oldPath) {
                let oldVideoURL = URL(fileURLWithPath: oldPath)
                let oldItemDir = oldVideoURL.deletingLastPathComponent()
                if oldVideoURL.standardizedFileURL.path != layout.videoFileURL.standardizedFileURL.path {
                    try? fm.createDirectory(at: layout.itemFolderURL, withIntermediateDirectories: true)
                    if let seriesDir = layout.seriesFolderURL {
                        try? fm.createDirectory(at: seriesDir, withIntermediateDirectories: true)
                    }
                    if (try? fm.moveItem(at: oldVideoURL, to: layout.videoFileURL)) != nil {
                        hasVideoOnDisk = true
                        didMutate = true
                    }
                    if let oldFiles = try? fm.contentsOfDirectory(at: oldItemDir, includingPropertiesForKeys: nil) {
                        for srcFile in oldFiles {
                            let dstFile = layout.itemFolderURL.appendingPathComponent(srcFile.lastPathComponent)
                            if !fm.fileExists(atPath: dstFile.path) {
                                try? fm.moveItem(at: srcFile, to: dstFile)
                            }
                        }
                    }
                    if let oldSeriesPath = entry.localSeriesFolderPath,
                       let newSeriesDir = layout.seriesFolderURL {
                        let oldSeriesURL = URL(fileURLWithPath: oldSeriesPath)
                        if oldSeriesURL.standardizedFileURL.path != newSeriesDir.standardizedFileURL.path {
                            for name in ["poster.jpg", "backdrop.jpg", "clearlogo.png", "donby.series.json"] {
                                let src = oldSeriesURL.appendingPathComponent(name)
                                let dst = newSeriesDir.appendingPathComponent(name)
                                if fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) {
                                    try? fm.moveItem(at: src, to: dst)
                                }
                            }
                            if let rem = try? fm.contentsOfDirectory(atPath: oldItemDir.path),
                               rem.filter({ $0 != ".DS_Store" }).isEmpty {
                                try? fm.removeItem(at: oldItemDir)
                            }
                            if let remSeries = try? fm.contentsOfDirectory(atPath: oldSeriesURL.path),
                               remSeries.filter({ $0 != ".DS_Store" }).isEmpty {
                                try? fm.removeItem(at: oldSeriesURL)
                            }
                        }
                    } else if let rem = try? fm.contentsOfDirectory(atPath: oldItemDir.path),
                              rem.filter({ $0 != ".DS_Store" }).isEmpty {
                        try? fm.removeItem(at: oldItemDir)
                    }
                }
            }

            if !hasVideoOnDisk,
               let store = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: entry.assetKey) {
                let meta = store.currentMeta()
                let expectedSize = max(meta.totalSize, entry.totalBytes)
                if expectedSize > 0, meta.totalSize == expectedSize,
                   store.verifyDiskCoverageForMaterialization(expectedSize: expectedSize) {
                    try? fm.createDirectory(at: layout.itemFolderURL, withIntermediateDirectories: true)
                    if let seriesDir = layout.seriesFolderURL {
                        try? fm.createDirectory(at: seriesDir, withIntermediateDirectories: true)
                    }
                    let legacySubDir = store.assetDirectory.appendingPathComponent("subtitles", isDirectory: true)
                    if let subFiles = try? fm.contentsOfDirectory(at: legacySubDir, includingPropertiesForKeys: nil) {
                        for srcSub in subFiles {
                            let dstSub = layout.itemFolderURL.appendingPathComponent(srcSub.lastPathComponent)
                            if !fm.fileExists(atPath: dstSub.path) {
                                try? fm.moveItem(at: srcSub, to: dstSub)
                            }
                        }
                    }
                    if Self.materializeAndCleanupIfIdle(store: store, assetKey: entry.assetKey, destinationURL: layout.videoFileURL, expectedSize: expectedSize) {
                        hasVideoOnDisk = true
                        didMutate = true
                    }
                }
            }

            guard hasVideoOnDisk else { continue }

            let needsPathUpdate = entry.localVideoFilePath != layout.videoFileURL.path ||
                entry.localFolderPath != layout.itemFolderURL.path ||
                entry.localSeriesFolderPath != layout.seriesFolderURL?.path ||
                entry.localPosterPath != layout.primaryPosterFileURL.path
            let needsMetadataOrArtwork = !fm.fileExists(atPath: layout.metadataFileURL.path) ||
                !fm.fileExists(atPath: layout.primaryPosterFileURL.path) ||
                (layout.seriesMetadataFileURL.map { !fm.fileExists(atPath: $0.path) } ?? false)

            if needsPathUpdate, let idx = entries.firstIndex(where: { $0.assetKey == entry.assetKey }) {
                entries[idx].applyLayoutPaths(layout)
                didMutate = true
            }

            if needsMetadataOrArtwork {
                let targetItem = entry.itemSnapshot
                let isUHD = server.map { $0.type == .uhdNative && DonbyMediaServiceRegistry.shared.isRegistered(.uhdNative) } ?? false
                func img(_ itemObj: EmbyItem?, _ idFallback: String?, _ kind: EmbyImageKind, _ width: Int) -> URL? {
                    guard let server else { return nil }
                    return itemObj.flatMap { EmbyClient.shared.imageURL(server: server, item: $0, kind: kind, maxWidth: width) }
                        ?? (isUHD ? nil : idFallback.flatMap { EmbyClient.shared.imageURL(server: server, itemId: $0, kind: kind, maxWidth: width) })
                }
                let fallbackP = entry.posterURLString.flatMap { URL(string: $0) }
                let itemPoster = img(targetItem, targetItem.id, .primary, 800) ?? fallbackP
                let itemArtwork: (poster: URL?, backdrop: URL?, thumb: URL?, logo: URL?, seasonPoster: URL?) = server != nil ? (
                    itemPoster,
                    img(targetItem, targetItem.id, .backdrop, 1920),
                    img(targetItem, targetItem.id, .thumb, 800),
                    img(targetItem, targetItem.id, .logo, 800),
                    isUHD ? nil : targetItem.seasonId.flatMap { EmbyClient.shared.imageURL(server: server!, itemId: $0, kind: .primary, maxWidth: 600) }
                ) : (
                    fallbackP,
                    targetItem.uhdBackdropURL.flatMap(URL.init(string:)),
                    targetItem.uhdThumbURL.flatMap(URL.init(string:)),
                    targetItem.uhdLogoURL.flatMap(URL.init(string:)),
                    nil
                )
                let seriesArtwork: (poster: URL?, backdrop: URL?, logo: URL?) = server != nil ? (
                    img(resolvedSeries, targetItem.seriesId, .primary, 800) ?? itemPoster,
                    img(resolvedSeries, targetItem.seriesId, .backdrop, 1920),
                    img(resolvedSeries, targetItem.seriesId, .logo, 800)
                ) : (
                    resolvedSeries?.uhdPosterURL.flatMap(URL.init(string:)) ?? fallbackP,
                    resolvedSeries?.uhdBackdropURL.flatMap(URL.init(string:)),
                    resolvedSeries?.uhdLogoURL.flatMap(URL.init(string:))
                )

                await downloadMetadataAndArtwork(
                    assetKey: entry.assetKey,
                    removalEpoch: removalEpochByKey[entry.assetKey] ?? 0,
                    server: fallbackServer,
                    item: targetItem,
                    seriesItem: resolvedSeries,
                    mediaSource: entry.mediaSourceSnapshot,
                    layout: layout,
                    headers: entry.headers,
                    itemArtworkURLs: itemArtwork,
                    seriesArtworkURLs: seriesArtwork
                )
                didMutate = true
            }
        }

        DonbyOfflineLibraryStorage.ensureRootDirectories()
        if didMutate { saveToDisk() }
    }

    func resolveCollisionFreeLayoutPaths(
        assetKey: String, serverId: UUID, item: EmbyItem, seriesItem: EmbyItem?, mediaSource: MediaSourceInfo, streamURL: URL
    ) -> OfflineLibraryPaths {
        let base = DonbyOfflineLibraryStorage.makeLayoutPaths(item: item, seriesItem: seriesItem, mediaSource: mediaSource, streamURL: streamURL)
        guard isVideoPathClaimedByDifferentAsset(layout: base, assetKey: assetKey, serverId: serverId, itemId: item.id, mediaSourceId: mediaSource.id) else { return base }
        let alnum = CharacterSet.alphanumerics
        let cleanId = String(DonbyTurboCacheEngine.canonicalAssetIdComponent(item.id).unicodeScalars.filter { alnum.contains($0) }.suffix(8))
        let cleanSrc = String(DonbyTurboCacheEngine.canonicalAssetIdComponent(mediaSource.id).unicodeScalars.filter { alnum.contains($0) }.suffix(6))
        let sameItemDiffSrc = entries.contains { $0.assetKey != assetKey && $0.itemId == item.id }
        let primaryToken = (sameItemDiffSrc && !cleanSrc.isEmpty) ? cleanSrc : (!cleanId.isEmpty ? cleanId : (!cleanSrc.isEmpty ? cleanSrc : "alt"))
        for attempt in 0..<16 {
            let token = attempt == 0 ? primaryToken : "\(primaryToken)-\(attempt + 1)"
            let candidate = DonbyOfflineLibraryStorage.makeLayoutPaths(item: item, seriesItem: seriesItem, mediaSource: mediaSource, streamURL: streamURL, disambiguator: token)
            if !isVideoPathClaimedByDifferentAsset(layout: candidate, assetKey: assetKey, serverId: serverId, itemId: item.id, mediaSourceId: mediaSource.id) { return candidate }
        }
        return DonbyOfflineLibraryStorage.makeLayoutPaths(item: item, seriesItem: seriesItem, mediaSource: mediaSource, streamURL: streamURL, disambiguator: "\(primaryToken)-\(UUID().uuidString.prefix(8))")
    }

    func isOwnedVideoFile(at videoURL: URL, metadataURL: URL, assetKey: String, serverId: UUID, itemId: String, mediaSourceId: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: videoURL.path),
              let data = try? Data(contentsOf: metadataURL),
              let sc = try? JSONDecoder().decode(OfflineEpisodeOrMovieSidecar.self, from: data) else { return false }
        return sc.assetKey == assetKey && sc.serverId == serverId && sc.item.id == itemId && sc.mediaSource.id == mediaSourceId && sc.videoFileName == videoURL.lastPathComponent
    }

    private func isVideoPathClaimedByDifferentAsset(layout: OfflineLibraryPaths, assetKey: String, serverId: UUID, itemId: String, mediaSourceId: String) -> Bool {
        let targetPath = layout.videoFileURL.standardizedFileURL.path
        if entries.contains(where: { $0.assetKey != assetKey && ($0.localVideoFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == targetPath) }) { return true }
        guard FileManager.default.fileExists(atPath: targetPath) else { return false }
        return !isOwnedVideoFile(at: layout.videoFileURL, metadataURL: layout.metadataFileURL, assetKey: assetKey, serverId: serverId, itemId: itemId, mediaSourceId: mediaSourceId)
    }
}
