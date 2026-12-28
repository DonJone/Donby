import Foundation
import DonbyCore
import DonbyKernelC

// MARK: - Task D: Offline Download Coordinator (Shares Pinned ChunkStore & ~/Movies/Donby Library)

@MainActor
public final class DonbyDownloadManager: ObservableObject {
    public static let shared = DonbyDownloadManager()

    @Published public internal(set) var entries: [DownloadEntry] = []
    @Published public private(set) var statusIndex: DonbyDownloadStatusIndex = .empty
    @Published public internal(set) var missingLocalFileAssetKeys: Set<String> = []
    /// Default to 1 focused multi-TCP download task so all 6-8 dedicated sockets saturate one file
    /// without 12+ cross-task sockets triggering server 429 rate-limiting or TCP contention.
    @Published public var maxConcurrentDownloads: Int = 1

    var workerTasks: [String: Task<Void, Never>] = [:]
    var auxTasks: [String: Task<Void, Never>] = [:]
    var workerEpochByKey: [String: UInt64] = [:]
    var removalEpochByKey: [String: UInt64] = [:]
    var removedAssetKeys: Set<String> = []
    var connectionBudgetByAssetKey: [String: Int] = [:]
    private var playbackPriorityTokens: [UUID: String?] = [:]
    var yieldedForPlaybackAssetKeys: Set<String> = []
    private var downloadActivityToken: NSObjectProtocol? = nil
    private let storageFileURL: URL
    public private(set) var manifestLoadFailed: Bool = false
    private var statusRevision: Int = 0
    private var lastProgressStatusSync: TimeInterval = 0
    private var lastDeferredSaveTime: TimeInterval = 0
    var playableBackingFileCache: [String: (localPath: String?, exists: Bool)] = [:]

    public var isYieldingForPlayback: Bool {
        !playbackPriorityTokens.isEmpty
    }

    private init() {
        DonbyOfflineLibraryStorage.ensureRootDirectories()
        let appSupport = DonbyStoragePaths.applicationSupportDirectoryURL
        let dir = appSupport.appendingPathComponent("Donby", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageFileURL = dir.appendingPathComponent("downloads_v1.json")
        loadFromDisk()
    }

    public func entry(for assetKey: String) -> DownloadEntry? {
        entries.first { $0.assetKey == assetKey }
    }

    public func entry(forItemId itemId: String, serverId: UUID? = nil) -> DownloadEntry? {
        entries.first { entry in
            entry.itemId == itemId && (serverId == nil || entry.serverId == serverId)
        }
    }

    public func isItemDownloadedOrActive(itemId: String, serverId: UUID? = nil) -> Bool {
        entries.contains { entry in
            guard entry.itemId == itemId, serverId == nil || entry.serverId == serverId else { return false }
            return entry.status == .queued || entry.status == .downloading
                || (entry.status == .completed && !isBackingFileMissing(for: entry))
        }
    }

    public func cleanupRedundantCacheIfMaterialized(assetKey: String) {
        guard let existing = entry(for: assetKey),
              existing.status == .completed,
              let localPath = existing.localVideoFilePath,
              FileManager.default.fileExists(atPath: localPath) else {
            return
        }
        DonbyTurboCacheEngine.shared.removeAsset(assetKey: assetKey, forceIncludePinned: true)
    }

    /// Returns the set of asset keys that still legitimately require a `pinned=true` cache directory:
    /// active/paused/failed downloads for resume, plus completed entries not yet materialized to `~/Movies/Donby`.
    public func activePinnedCacheAssetKeys() -> Set<String> {
        var valid = Set<String>()
        if manifestLoadFailed {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: DonbyTurboCacheEngine.shared.cacheRootDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            valid.formUnion(dirs.map(\.lastPathComponent))
        }
        for entry in entries {
            switch entry.status {
            case .queued, .downloading, .paused, .failed:
                valid.insert(entry.assetKey)
            case .completed:
                if let localPath = entry.localVideoFilePath,
                   FileManager.default.fileExists(atPath: localPath) {
                    continue
                }
                valid.insert(entry.assetKey)
            }
        }
        return valid
    }

    func bumpWorkerEpoch(for assetKey: String) -> UInt64 {
        let next = (workerEpochByKey[assetKey] ?? 0) &+ 1
        workerEpochByKey[assetKey] = next
        return next
    }

    func bumpRemovalEpoch(for assetKey: String) -> UInt64 {
        let next = (removalEpochByKey[assetKey] ?? 0) &+ 1
        removalEpochByKey[assetKey] = next
        return next
    }

    func isCurrentWorkerEpoch(assetKey: String, epoch: UInt64) -> Bool {
        !removedAssetKeys.contains(assetKey) && workerEpochByKey[assetKey] == epoch
    }

    func isAssetActiveForWrites(assetKey: String, removalEpoch: UInt64) -> Bool {
        !removedAssetKeys.contains(assetKey)
            && (removalEpochByKey[assetKey] ?? 0) == removalEpoch
            && entries.contains(where: { $0.assetKey == assetKey })
    }

    public func isBackingFileMissing(for entry: DownloadEntry) -> Bool {
        guard entry.status == .completed else { return false }
        if missingLocalFileAssetKeys.contains(entry.assetKey) {
            return true
        }
        if let cached = playableBackingFileCache[entry.assetKey], cached.localPath == entry.localVideoFilePath {
            return !cached.exists
        }
        return !hasPlayableBackingFile(for: entry)
    }

    public func completedEntry(forLocalVideoPath path: String) -> DownloadEntry? {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return entries.first { entry in
            guard entry.status == .completed,
                  let lp = entry.localVideoFilePath else {
                return false
            }
            return URL(fileURLWithPath: lp).standardizedFileURL.path == normalized && hasPlayableBackingFile(for: entry)
        }
    }

    public func updateOfflinePlaybackProgress(
        itemId: String,
        played: Bool? = nil,
        positionSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        persistDiskNow: Bool = true
    ) {
        var didChange = false
        var sidecarUpdates: [(sidecarURL: URL, snapshot: EmbyItem)] = []
        for idx in entries.indices where entries[idx].itemId == itemId {
            var snapshot = entries[idx].itemSnapshot
            var ud = snapshot.userData ?? EmbyUserData()
            if let played {
                ud.played = played
                if played {
                    ud.playedPercentage = 100.0
                    ud.playbackPositionTicks = 0
                } else if (positionSeconds ?? 0) <= 0 {
                    ud.playedPercentage = 0.0
                    ud.playbackPositionTicks = 0
                }
            }
            if let pos = positionSeconds, pos >= 0 {
                ud.playbackPositionTicks = Int64(pos * 10_000_000.0)
                if let dur = durationSeconds, dur > 0 {
                    let pct = min(100.0, max(0.0, (pos / dur) * 100.0))
                    ud.playedPercentage = pct
                    if pct >= 92.0 {
                        ud.played = true
                    }
                } else if pos == 0 && played != true {
                    ud.playedPercentage = 0.0
                }
            }
            snapshot.userData = ud
            entries[idx].itemSnapshot = snapshot
            didChange = true

            if persistDiskNow, let localPath = entries[idx].localVideoFilePath {
                let videoURL = URL(fileURLWithPath: localPath)
                let stem = videoURL.deletingPathExtension().lastPathComponent
                let sidecarURL = videoURL.deletingLastPathComponent().appendingPathComponent("\(stem).meta.json")
                sidecarUpdates.append((sidecarURL: sidecarURL, snapshot: snapshot))
            }
        }
        if !sidecarUpdates.isEmpty {
            Task.detached(priority: .utility) {
                let decoder = JSONDecoder()
                let encoder = JSONEncoder()
                for update in sidecarUpdates {
                    if let d = try? Data(contentsOf: update.sidecarURL),
                       var sidecar = try? decoder.decode(OfflineEpisodeOrMovieSidecar.self, from: d) {
                        sidecar.item = update.snapshot
                        if let encoded = try? encoder.encode(sidecar) {
                            try? encoded.write(to: update.sidecarURL, options: .atomic)
                        }
                    }
                }
            }
        }
        if didChange {
            if persistDiskNow {
                lastDeferredSaveTime = ProcessInfo.processInfo.systemUptime
                saveToDisk()
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastDeferredSaveTime >= 10.0 {
                    lastDeferredSaveTime = now
                    saveToDisk()
                }
            }
        }
    }

    public func completedEntry(for itemId: String, serverId: UUID? = nil, mediaSourceId: String? = nil) -> DownloadEntry? {
        entries.first { entry in
            entry.itemId == itemId &&
            entry.status == .completed &&
            (serverId == nil || entry.serverId == serverId) &&
            (mediaSourceId == nil || mediaSourceId?.isEmpty == true || entry.mediaSourceId == mediaSourceId) &&
            hasPlayableBackingFile(for: entry)
        }
    }

    public func activeOrCompletedEntry(for itemId: String, serverId: UUID? = nil, mediaSourceId: String? = nil) -> DownloadEntry? {
        if let done = completedEntry(for: itemId, serverId: serverId, mediaSourceId: mediaSourceId) {
            return done
        }
        return entries.first { entry in
            entry.itemId == itemId &&
            (serverId == nil || entry.serverId == serverId) &&
            (mediaSourceId == nil || mediaSourceId?.isEmpty == true || entry.mediaSourceId == mediaSourceId)
        }
    }

    func hasPlayableBackingFile(for entry: DownloadEntry) -> Bool {
        if let localPath = entry.localVideoFilePath,
           FileManager.default.fileExists(atPath: localPath) {
            return true
        }
        return DonbyTurboCacheEngine.shared.hasPlayableCacheBacking(assetKey: entry.assetKey)
    }

    public func offlinePlayableResource(for entry: DownloadEntry) -> ResolvedPlaybackResource? {
        let videoURL: URL
        let existingStore = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: entry.assetKey)
        if let localPath = entry.localVideoFilePath, FileManager.default.fileExists(atPath: localPath) {
            videoURL = URL(fileURLWithPath: localPath)
        } else if let existingStore,
                  existingStore.currentMeta().isFullyCached,
                  FileManager.default.fileExists(atPath: existingStore.dataFileURL.path) {
            videoURL = existingStore.dataFileURL
        } else {
            return nil
        }

        let legacySubDir = existingStore?.assetDirectory.appendingPathComponent("subtitles", isDirectory: true)
            ?? DonbyTurboCacheEngine.shared.cacheRootDirectory
                .appendingPathComponent(entry.assetKey, isDirectory: true)
                .appendingPathComponent("subtitles", isDirectory: true)
        let localDir = entry.localFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        var resolvedSubs: [SubtitleResourceItem] = []
        for sub in entry.offlineSubtitles {
            if let localDir {
                let candidate = localDir.appendingPathComponent(sub.localFileName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    resolvedSubs.append(SubtitleResourceItem(name: sub.name, url: candidate, streamIndex: sub.streamIndex, codec: sub.codec, language: sub.language, isExternal: sub.isExternal))
                    continue
                }
            }
            let legacyCandidate = legacySubDir.appendingPathComponent(sub.localFileName)
            if FileManager.default.fileExists(atPath: legacyCandidate.path) {
                resolvedSubs.append(SubtitleResourceItem(name: sub.name, url: legacyCandidate, streamIndex: sub.streamIndex, codec: sub.codec, language: sub.language, isExternal: sub.isExternal))
            }
        }
        return ResolvedPlaybackResource(
            streamURL: videoURL,
            headers: [:],
            playSessionId: "offline-\(entry.assetKey)",
            mediaSource: entry.mediaSourceSnapshot,
            subtitleURLs: resolvedSubs,
            isDirectStream: true,
            routeNote: entry.localVideoFilePath != nil ? "离线媒体库 (~/Movies/Donby)" : "本地离线缓存 (Pinned ChunkStore)"
        )
    }

    @discardableResult
    public func enqueueDownload(
        server: EmbyServerConfig,
        item: EmbyItem,
        seriesItem: EmbyItem? = nil,
        resource: ResolvedPlaybackResource,
        title: String,
        subtitle: String?,
        posterURLString: String?,
        itemArtworkURLs: (poster: URL?, backdrop: URL?, thumb: URL?, logo: URL?, seasonPoster: URL?) = (nil, nil, nil, nil, nil),
        seriesArtworkURLs: (poster: URL?, backdrop: URL?, logo: URL?) = (nil, nil, nil),
        connectionBudgetPerTask: Int = 3,
        origin: DownloadOrigin = .manualDownload
    ) -> DownloadEnqueueOutcome {
        let assetKey = DonbyTurboCacheEngine.makeAssetKey(
            serverId: server.id,
            itemId: item.id,
            mediaSourceId: resource.mediaSource.id
        )
        removedAssetKeys.remove(assetKey)
        missingLocalFileAssetKeys.remove(assetKey)

        let layout = resolveCollisionFreeLayoutPaths(
            assetKey: assetKey,
            serverId: server.id,
            item: item,
            seriesItem: seriesItem,
            mediaSource: resource.mediaSource,
            streamURL: resource.streamURL
        )
        try? FileManager.default.createDirectory(at: layout.itemFolderURL, withIntermediateDirectories: true)
        if let seriesDir = layout.seriesFolderURL {
            try? FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)
        }

        let preferredDownloadURL = resource.downloadURL ?? DownloadEntry.derivePreferredDownloadURL(from: resource.streamURL)
        let existingIdx = entries.firstIndex(where: { $0.assetKey == assetKey })
        let existingEntry = existingIdx.map { entries[$0] }
        let alreadyOnDisk = isOwnedVideoFile(at: layout.videoFileURL, metadataURL: layout.metadataFileURL, assetKey: assetKey, serverId: server.id, itemId: item.id, mediaSourceId: resource.mediaSource.id)
            || (existingEntry?.localVideoFilePath.map { FileManager.default.fileExists(atPath: $0) } ?? false)
        let hasCacheBacking = DonbyTurboCacheEngine.shared.hasPlayableCacheBacking(assetKey: assetKey)

        if let idx = existingIdx {
            entries[idx].isHiddenFromQueue = false
            if entries[idx].status == .downloading || entries[idx].status == .queued {
                saveToDisk()
                return .alreadyInProgress
            }
            if entries[idx].status == .completed && (alreadyOnDisk || hasCacheBacking) {
                if !alreadyOnDisk && hasCacheBacking {
                    let store = DonbyTurboCacheEngine.shared.store(for: assetKey, persistDisk: true)
                    let total = max(store.currentMeta().totalSize, entries[idx].totalBytes)
                    entries[idx].status = .downloading
                    entries[idx].applyLayoutPaths(layout)
                    saveToDisk()
                    startBackgroundMaterialization(assetKey: assetKey, store: store, layout: layout, expectedSize: total)
                    return .resumed
                }
                saveToDisk()
                return .alreadyCompleted
            }
        }

        let store: TieredAssetChunkStore?
        if alreadyOnDisk {
            store = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: assetKey)
        } else {
            let pinnedStore = DonbyTurboCacheEngine.shared.store(for: assetKey, persistDisk: true)
            pinnedStore.setPinned(true)
            if let knownSize = resource.mediaSource.size, knownSize > 0 {
                pinnedStore.setTotalSize(knownSize, sourceURL: resource.streamURL.absoluteString)
            }
            store = pinnedStore
        }
        let existingMeta = store?.currentMeta()
        let needsBackgroundMaterialize = (existingMeta?.isFullyCached == true) && !alreadyOnDisk
        let removalEpoch = removalEpochByKey[assetKey] ?? 0
        let outcome: DownloadEnqueueOutcome

        if let idx = existingIdx {
            let prevStatus = entries[idx].status
            entries[idx].streamURLString = resource.streamURL.absoluteString
            entries[idx].downloadURLString = preferredDownloadURL.absoluteString
            entries[idx].headers = resource.headers
            entries[idx].applyLayoutPaths(layout)
            if origin == .manualDownload {
                entries[idx].origin = .manualDownload
            }
            if alreadyOnDisk {
                entries[idx].status = .completed
                entries[idx].errorMessage = nil
                outcome = .alreadyCompleted
            } else if needsBackgroundMaterialize {
                entries[idx].status = .downloading
                entries[idx].errorMessage = nil
                outcome = (prevStatus == .completed) ? .queued : .resumed
            } else {
                if prevStatus == .completed {
                    entries[idx].downloadedBytes = existingMeta?.cachedBytes ?? 0
                }
                entries[idx].status = .queued
                entries[idx].errorMessage = nil
                outcome = (prevStatus == .completed) ? .queued : .resumed
            }
        } else {
            let diskBytes: Int64 = alreadyOnDisk
                ? (((try? FileManager.default.attributesOfItem(atPath: layout.videoFileURL.path))?[.size] as? NSNumber)?.int64Value ?? 0)
                : 0
            let resolvedTotal = max(existingMeta?.totalSize ?? 0, max(resource.mediaSource.size ?? 0, diskBytes))
            var newEntry = DownloadEntry(
                assetKey: assetKey,
                serverId: server.id,
                serverName: server.name,
                itemId: item.id,
                mediaSourceId: resource.mediaSource.id,
                title: title,
                subtitle: subtitle,
                posterURLString: posterURLString,
                resolutionBadge: item.resolutionBadge,
                streamURLString: resource.streamURL.absoluteString,
                downloadURLString: preferredDownloadURL.absoluteString,
                headers: resource.headers,
                itemSnapshot: item,
                mediaSourceSnapshot: resource.mediaSource,
                status: alreadyOnDisk ? .completed : (needsBackgroundMaterialize ? .downloading : .queued),
                totalBytes: resolvedTotal,
                downloadedBytes: alreadyOnDisk ? max(diskBytes, existingMeta?.cachedBytes ?? 0) : (existingMeta?.cachedBytes ?? 0),
                speedMBs: 0.0,
                errorMessage: nil,
                origin: origin,
                isHiddenFromQueue: false
            )
            newEntry.applyLayoutPaths(layout)
            entries.insert(newEntry, at: 0)
            outcome = alreadyOnDisk ? .alreadyCompleted : .queued
        }
        saveToDisk()

        auxTasks[assetKey]?.cancel()
        auxTasks[assetKey] = Task { [weak self] in
            guard let self else { return }
            await self.downloadMetadataAndArtwork(
                assetKey: assetKey,
                removalEpoch: removalEpoch,
                server: server,
                item: item,
                seriesItem: seriesItem,
                mediaSource: resource.mediaSource,
                layout: layout,
                headers: resource.headers,
                itemArtworkURLs: itemArtworkURLs,
                seriesArtworkURLs: seriesArtworkURLs
            )
            await self.downloadExternalSubtitles(
                assetKey: assetKey,
                removalEpoch: removalEpoch,
                subtitles: resource.subtitleURLs,
                headers: resource.headers,
                layout: layout,
                server: server,
                item: item,
                mediaSource: resource.mediaSource
            )
        }

        connectionBudgetByAssetKey[assetKey] = max(1, min(8, connectionBudgetPerTask))
        if needsBackgroundMaterialize, let store {
            let total = max(existingMeta?.totalSize ?? 0, 0)
            startBackgroundMaterialization(assetKey: assetKey, store: store, layout: layout, expectedSize: total)
        } else if !alreadyOnDisk {
            scheduleQueue(connectionBudgetPerTask: connectionBudgetPerTask)
        }
        return outcome
    }

    private func startBackgroundMaterialization(
        assetKey: String,
        store: TieredAssetChunkStore,
        layout: OfflineLibraryPaths,
        expectedSize: Int64
    ) {
        workerTasks[assetKey]?.cancel()
        let epoch = bumpWorkerEpoch(for: assetKey)
        workerTasks[assetKey] = Task.detached(priority: .utility) {
            if Task.isCancelled { return }
            let ok = Self.materializeAndCleanupIfIdle(
                store: store,
                assetKey: assetKey,
                destinationURL: layout.videoFileURL,
                expectedSize: expectedSize
            )
            if Task.isCancelled { return }
            await MainActor.run {
                let mgr = DonbyDownloadManager.shared
                guard mgr.isCurrentWorkerEpoch(assetKey: assetKey, epoch: epoch) else { return }
                if ok {
                    mgr.markCompleted(assetKey: assetKey, totalBytes: expectedSize)
                } else {
                    mgr.markFailed(assetKey: assetKey, message: L10n.t("download.error.writeFailed", "离线文件写入失败，请检查磁盘空间或权限"))
                }
            }
        }
    }

    public func pauseDownload(assetKey: String) {
        yieldedForPlaybackAssetKeys.remove(assetKey)
        _ = bumpWorkerEpoch(for: assetKey)
        workerTasks[assetKey]?.cancel()
        workerTasks.removeValue(forKey: assetKey)
        if let idx = entries.firstIndex(where: { $0.assetKey == assetKey }) {
            if entries[idx].status == .downloading || entries[idx].status == .queued {
                if let store = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: assetKey) {
                    let persistedBytes = store.cachedBytesFast()
                    if persistedBytes > 0 {
                        entries[idx].downloadedBytes = max(entries[idx].downloadedBytes, persistedBytes)
                    }
                }
                entries[idx].status = .paused
                entries[idx].speedMBs = 0.0
                saveToDisk()
            }
        }
        scheduleQueue()
    }

    /// Temporarily yields active offline downloads while remote streaming playback is active so
    /// instant playback (秒播) and 4K streaming receive 100% of bandwidth & server delivery slots.
    /// Automatically resumes yielded downloads when `endPlaybackNetworkPriority(token:)` is called.
    @discardableResult
    public func beginPlaybackNetworkPriority(activeAssetKey: String? = nil) -> UUID {
        let token = UUID()
        let wasYielding = !playbackPriorityTokens.isEmpty
        playbackPriorityTokens[token] = activeAssetKey

        var didYieldAny = false
        for idx in entries.indices where entries[idx].status == .downloading {
            let key = entries[idx].assetKey
            _ = bumpWorkerEpoch(for: key)
            workerTasks[key]?.cancel()
            workerTasks.removeValue(forKey: key)
            if let store = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key) {
                let persistedBytes = store.cachedBytesFast()
                if persistedBytes > 0 {
                    entries[idx].downloadedBytes = max(entries[idx].downloadedBytes, persistedBytes)
                }
            }
            entries[idx].status = .queued
            entries[idx].speedMBs = 0.0
            yieldedForPlaybackAssetKeys.insert(key)
            didYieldAny = true
        }
        if didYieldAny {
            saveToDisk()
            syncDownloadActivityAssertion()
            if !wasYielding {
                DonbyLogger.shared.log("在线播放启动，已自动让渡后台离线下载带宽以保障秒播与流畅播放", level: .info, subsystem: "Download")
            }
        }
        return token
    }

    public func endPlaybackNetworkPriority(token: UUID) {
        guard playbackPriorityTokens.removeValue(forKey: token) != nil else { return }
        guard playbackPriorityTokens.isEmpty else { return }
        let resumedCount = yieldedForPlaybackAssetKeys.count
        yieldedForPlaybackAssetKeys.removeAll()
        if resumedCount > 0 {
            DonbyLogger.shared.log("在线播放结束，自动恢复 \(resumedCount) 个后台离线下载任务", level: .info, subsystem: "Download")
        }
        scheduleQueue()
    }

    public func resumeDownload(assetKey: String, connectionBudgetPerTask: Int = 3) {
        connectionBudgetByAssetKey[assetKey] = max(1, min(8, connectionBudgetPerTask))
        if let idx = entries.firstIndex(where: { $0.assetKey == assetKey }) {
            if entries[idx].status != .completed {
                entries[idx].status = .queued
                entries[idx].errorMessage = nil
                entries[idx].isHiddenFromQueue = false
                saveToDisk()
            }
        }
        scheduleQueue(connectionBudgetPerTask: connectionBudgetPerTask)
    }

    public func promoteToManualDownload(assetKey: String) {
        guard let idx = entries.firstIndex(where: { $0.assetKey == assetKey }),
              entries[idx].origin != .manualDownload else { return }
        entries[idx].origin = .manualDownload
        saveToDisk()
    }

    @discardableResult
    public func removeAutoArchivedAfterPlayback(itemId: String, mediaSourceId: String? = nil) -> DownloadEntry? {
        guard let target = entries.first(where: { entry in
            entry.origin == .autoArchivedFromCache &&
            entry.itemId == itemId &&
            (mediaSourceId == nil || mediaSourceId?.isEmpty == true || entry.mediaSourceId == mediaSourceId)
        }) else {
            return nil
        }
        removeDownload(assetKey: target.assetKey, deleteCachedData: true)
        return target
    }

    public func removeDownload(assetKey: String, deleteCachedData: Bool = true) {
        yieldedForPlaybackAssetKeys.remove(assetKey)
        missingLocalFileAssetKeys.remove(assetKey)
        removedAssetKeys.insert(assetKey)
        _ = bumpWorkerEpoch(for: assetKey)
        _ = bumpRemovalEpoch(for: assetKey)
        workerTasks[assetKey]?.cancel()
        workerTasks.removeValue(forKey: assetKey)
        auxTasks[assetKey]?.cancel()
        auxTasks.removeValue(forKey: assetKey)
        let removedEntry = entries.first { $0.assetKey == assetKey }
        entries.removeAll { $0.assetKey == assetKey }
        saveToDisk()
        if deleteCachedData {
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: assetKey, forceIncludePinned: true)
            if let removedEntry {
                cleanupOfflineMediaFiles(for: removedEntry)
            }
        } else {
            DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: assetKey)?.setPinned(false)
            if let removedEntry {
                let hasVideo = removedEntry.localVideoFilePath.map { FileManager.default.fileExists(atPath: $0) } ?? false
                if !hasVideo {
                    cleanupOfflineMediaFiles(for: removedEntry)
                }
            }
        }
        scheduleQueue()
    }

    func syncDownloadActivityAssertion() {
        let hasActive = entries.contains { $0.status == .downloading }
        if hasActive, downloadActivityToken == nil {
            downloadActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Donby offline media download"
            )
        } else if !hasActive, let token = downloadActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            downloadActivityToken = nil
        }
    }

    public func resumeCompanionDownloadsIfHealthy() {
        guard !playbackPriorityTokens.isEmpty, dk_net_get_download_companion_rate_limit_bps() > 0 else { return }
        scheduleQueue(connectionBudgetPerTask: 1)
    }

    func scheduleQueue(connectionBudgetPerTask: Int? = nil) {
        defer { syncDownloadActivityAssertion() }
        let isCompanionMode = !playbackPriorityTokens.isEmpty
        if isCompanionMode && dk_net_get_download_companion_rate_limit_bps() <= 0 {
            return
        }
        let maxTasks = isCompanionMode ? 1 : max(1, maxConcurrentDownloads)
        let activeCount = entries.filter { $0.status == .downloading }.count
        guard activeCount < maxTasks else { return }

        for idx in entries.indices where entries[idx].status == .queued {
            let currentlyActive = entries.filter { $0.status == .downloading }.count
            if currentlyActive >= maxTasks { break }
            entries[idx].status = .downloading
            entries[idx].errorMessage = nil
            saveToDisk()
            let requestedBudget = connectionBudgetByAssetKey[entries[idx].assetKey] ?? connectionBudgetPerTask ?? 6
            let effectiveBudget = isCompanionMode ? 1 : (maxTasks > 1 ? max(1, requestedBudget / maxTasks) : requestedBudget)
            startDownloadWorker(for: entries[idx], connectionBudget: effectiveBudget)
        }
    }

    func updateProgress(assetKey: String, downloadedBytes: Int64, totalBytes: Int64, speedMBs: Double) {
        guard let idx = entries.firstIndex(where: { $0.assetKey == assetKey }),
              entries[idx].status == .downloading else { return }
        entries[idx].downloadedBytes = downloadedBytes
        if totalBytes > 0 { entries[idx].totalBytes = totalBytes }
        entries[idx].speedMBs = speedMBs
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProgressStatusSync >= 1.0 {
            lastProgressStatusSync = now
            rebuildStatusIndex(forceFileCheck: false)
        }
    }

    func markCompleted(assetKey: String, totalBytes: Int64) {
        workerTasks.removeValue(forKey: assetKey)
        guard !removedAssetKeys.contains(assetKey) else { return }
        missingLocalFileAssetKeys.remove(assetKey)
        playableBackingFileCache.removeValue(forKey: assetKey)
        if let idx = entries.firstIndex(where: { $0.assetKey == assetKey }) {
            entries[idx].status = .completed
            if totalBytes > 0 {
                entries[idx].totalBytes = totalBytes
                entries[idx].downloadedBytes = totalBytes
            }
            entries[idx].speedMBs = 0.0
            entries[idx].errorMessage = nil
            DonbyLogger.shared.log("离线下载完成: \(entries[idx].title)", level: .info, subsystem: "Download")
        }
        saveToDisk()
        scheduleQueue()
    }

    func markFailed(assetKey: String, message: String) {
        workerTasks.removeValue(forKey: assetKey)
        guard !removedAssetKeys.contains(assetKey) else { return }
        if let idx = entries.firstIndex(where: { $0.assetKey == assetKey }) {
            entries[idx].status = .failed
            entries[idx].speedMBs = 0.0
            entries[idx].errorMessage = message
            DonbyLogger.shared.log("离线下载失败 (\(entries[idx].title)): \(message)", level: .error, subsystem: "Download")
        }
        saveToDisk()
        scheduleQueue()
    }

    private func cachedHasPlayableBackingFile(for entry: DownloadEntry, forceFileCheck: Bool) -> Bool {
        if !forceFileCheck, let cached = playableBackingFileCache[entry.assetKey], cached.localPath == entry.localVideoFilePath {
            return cached.exists
        }
        let exists = hasPlayableBackingFile(for: entry)
        playableBackingFileCache[entry.assetKey] = (localPath: entry.localVideoFilePath, exists: exists)
        return exists
    }

    func rebuildStatusIndex(forceFileCheck: Bool = true) {
        if forceFileCheck {
            let validKeys = Set(entries.map(\.assetKey))
            playableBackingFileCache = playableBackingFileCache.filter { validKeys.contains($0.key) }
        }
        var completedIds = Set<String>()
        var inProgress: [String: Double] = [:]
        var seriesIdCounts: [String: Int] = [:]
        var seriesNameCounts: [String: Int] = [:]
        var seenSeriesEpisodes = Set<String>()
        var missingSet = Set<String>()

        for entry in entries {
            if entry.status == .completed {
                if cachedHasPlayableBackingFile(for: entry, forceFileCheck: forceFileCheck) {
                    completedIds.insert(entry.itemId)
                    if entry.itemSnapshot.isEpisode, seenSeriesEpisodes.insert(entry.itemId).inserted {
                        if let sId = entry.itemSnapshot.seriesId, !sId.isEmpty {
                            seriesIdCounts[sId, default: 0] += 1
                        }
                        if let sName = entry.itemSnapshot.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                           !sName.isEmpty {
                            seriesNameCounts[sName, default: 0] += 1
                        }
                    }
                } else {
                    missingSet.insert(entry.assetKey)
                }
            } else if entry.status == .downloading || entry.status == .queued {
                let quantized = (max(0.0, min(1.0, entry.progressFraction)) * 100.0).rounded() / 100.0
                inProgress[entry.itemId] = max(inProgress[entry.itemId] ?? 0, quantized)
            }
        }

        if forceFileCheck && missingLocalFileAssetKeys != missingSet {
            missingLocalFileAssetKeys = missingSet
        }

        if statusIndex.completedItemIds == completedIds &&
           statusIndex.inProgressByItemId == inProgress &&
           statusIndex.completedCountBySeriesId == seriesIdCounts &&
           statusIndex.completedCountBySeriesName == seriesNameCounts {
            return
        }

        statusRevision &+= 1
        statusIndex = DonbyDownloadStatusIndex(
            revision: statusRevision,
            completedItemIds: completedIds,
            inProgressByItemId: inProgress,
            completedCountBySeriesId: seriesIdCounts,
            completedCountBySeriesName: seriesNameCounts
        )
    }

    private func loadFromDisk() {
        defer { rebuildStatusIndex() }
        guard FileManager.default.fileExists(atPath: storageFileURL.path) else { manifestLoadFailed = false; return }
        do {
            let data = try Data(contentsOf: storageFileURL)
            let decoded = try JSONDecoder().decode([DownloadEntry].self, from: data)
            manifestLoadFailed = false
            self.entries = decoded.map { var c = $0; if c.status == .downloading { c.status = .paused; c.speedMBs = 0.0 }; return c }
        } catch {
            manifestLoadFailed = true
            let bak = storageFileURL.appendingPathExtension("corrupt")
            if !FileManager.default.fileExists(atPath: bak.path) { try? FileManager.default.copyItem(at: storageFileURL, to: bak) }
            DonbyLogger.shared.log("[Download] Manifest load failed, preserving pinned caches: \(error.localizedDescription)", level: .error, subsystem: "Download")
        }
    }

    func saveToDisk() {
        rebuildStatusIndex()
        guard !manifestLoadFailed else { return }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: storageFileURL, options: .atomic)
        }
    }
}
