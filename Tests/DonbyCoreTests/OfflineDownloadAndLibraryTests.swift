import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

@Suite(.serialized)
struct OfflineDownloadAndLibraryTests {
    private func makeTestServer(id: UUID = UUID()) -> EmbyServerConfig {
        EmbyServerConfig(
            id: id,
            name: "TestServer",
            type: .emby,
            host: "127.0.0.1",
            port: 8096,
            isHttps: false,
            username: "tester",
            accessToken: "tok"
        )
    }

    private func makeMovieItem(id: String, name: String, year: Int = 2024) -> EmbyItem {
        EmbyItem(
            id: id,
            name: name,
            type: "Movie",
            productionYear: year,
            container: "mkv"
        )
    }

    private func makeEpisodeItem(
        id: String,
        name: String,
        seriesId: String,
        seriesName: String,
        season: Int,
        episode: Int
    ) -> EmbyItem {
        EmbyItem(
            id: id,
            name: name,
            type: "Episode",
            productionYear: 2024,
            container: "mkv",
            seriesId: seriesId,
            seriesName: seriesName,
            indexNumber: episode,
            parentIndexNumber: season
        )
    }

    private func makeResource(itemId: String, sourceId: String, url: String = "http://127.0.0.1:9/video.mkv") -> ResolvedPlaybackResource {
        let ms = MediaSourceInfo(id: sourceId, name: "4K MKV", path: url, container: "mkv", size: 1024)
        return ResolvedPlaybackResource(
            streamURL: URL(string: url)!,
            headers: [:],
            playSessionId: "ps-\(itemId)",
            mediaSource: ms,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "test"
        )
    }

    @MainActor
    private func resetDownloadManager() {
        let mgr = DonbyDownloadManager.shared
        for entry in mgr.entries {
            mgr.removeDownload(assetKey: entry.assetKey, deleteCachedData: true)
        }
    }

    @Test @MainActor func externalFinderDeletionReconcilesAndBlocksResurrection() async throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let movie = makeMovieItem(id: "mv-reconcile-1", name: "Reconcile Movie")
        let resource = makeResource(itemId: movie.id, sourceId: "src-1")
        let layout = DonbyOfflineLibraryStorage.makeLayoutPaths(
            item: movie,
            seriesItem: nil,
            mediaSource: resource.mediaSource,
            streamURL: resource.streamURL
        )
        try FileManager.default.createDirectory(at: layout.itemFolderURL, withIntermediateDirectories: true)
        try Data("fake-mkv".utf8).write(to: layout.videoFileURL, options: .atomic)
        try Data("fake-thumb".utf8).write(to: layout.thumbFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
            assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: movie.id, mediaSourceId: "src-1"),
            server: server,
            item: movie,
            mediaSource: resource.mediaSource,
            layout: layout,
            subtitles: []
        )

        let outcome = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: movie,
            resource: resource,
            title: movie.name,
            subtitle: nil,
            posterURLString: nil
        )
        #expect(outcome == .alreadyCompleted)

        let entry = try #require(DonbyDownloadManager.shared.completedEntry(for: movie.id, serverId: server.id))
        #expect(!DonbyDownloadManager.shared.isBackingFileMissing(for: entry))
        #expect(DonbyDownloadManager.shared.statusIndex.isItemDownloaded(movie))
        #expect(DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: DonbyDownloadManager.shared.entries).count == 1)

        // Simulate user deleting the video file in Finder while keeping orphan sidecar/thumb
        try FileManager.default.removeItem(at: layout.videoFileURL)
        await DonbyDownloadManager.shared.reconcilePlayableFilesAsync()

        #expect(DonbyDownloadManager.shared.missingLocalFileAssetKeys.contains(entry.assetKey))
        #expect(DonbyDownloadManager.shared.isBackingFileMissing(for: entry))
        #expect(!DonbyDownloadManager.shared.statusIndex.isItemDownloaded(movie))
        #expect(!FileManager.default.fileExists(atPath: layout.metadataFileURL.path))
        #expect(!FileManager.default.fileExists(atPath: layout.thumbFileURL.path))
        #expect(DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: DonbyDownloadManager.shared.entries).isEmpty)

        // Re-enqueuing an externally deleted completed item must transition back to .queued
        let reEnqueue = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: movie,
            resource: resource,
            title: movie.name,
            subtitle: nil,
            posterURLString: nil
        )
        #expect(reEnqueue == .queued)
        #expect(!DonbyDownloadManager.shared.missingLocalFileAssetKeys.contains(entry.assetKey))
    }

    @Test @MainActor func zeroZombieMetaDirectoryOnReadOnlyAndRemoveChecks() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }
        let server = makeTestServer()
        let missingKey = "nonexistent_zombie_check_\(UUID().uuidString)"
        let expectedDir = DonbyTurboCacheEngine.shared.cacheRootDirectory.appendingPathComponent(missingKey, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: expectedDir) }

        #expect(DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: missingKey) == nil)
        #expect(!DonbyTurboCacheEngine.shared.hasPlayableCacheBacking(assetKey: missingKey))
        #expect(DonbyDownloadManager.shared.completedEntry(for: "missing-item-\(missingKey)") == nil)
        DonbyDownloadManager.shared.removeDownload(assetKey: missingKey, deleteCachedData: false)

        #expect(!FileManager.default.fileExists(atPath: expectedDir.path))
        #expect(!FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent("meta.json").path))
        // Re-enqueuing when alreadyOnDisk == true must NOT create an empty pinned ChunkStore directory
        let preCachedMovie = makeMovieItem(id: "mv-preexisting", name: "Preexisting Disk Movie")
        let preRes = makeResource(itemId: preCachedMovie.id, sourceId: "src-pre")
        let preKey = DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: preCachedMovie.id, mediaSourceId: "src-pre")
        let preCacheDir = DonbyTurboCacheEngine.shared.cacheRootDirectory.appendingPathComponent(preKey, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: preCacheDir) }
        let preLayout = DonbyOfflineLibraryStorage.makeLayoutPaths(
            item: preCachedMovie,
            seriesItem: nil,
            mediaSource: preRes.mediaSource,
            streamURL: preRes.streamURL
        )
        try FileManager.default.createDirectory(at: preLayout.itemFolderURL, withIntermediateDirectories: true)
        try Data("preexisting".utf8).write(to: preLayout.videoFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: preKey, server: server, item: preCachedMovie, mediaSource: preRes.mediaSource, layout: preLayout, subtitles: [])
        let preOutcome = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: preCachedMovie,
            resource: preRes,
            title: preCachedMovie.name,
            subtitle: nil,
            posterURLString: nil
        )
        #expect(preOutcome == .alreadyCompleted)
        #expect(!FileManager.default.fileExists(atPath: preCacheDir.path))
        #expect(!FileManager.default.fileExists(atPath: preCacheDir.appendingPathComponent("meta.json").path))
    }

    @Test @MainActor func clearFailedAndRemoveWithoutCacheDeletePrunesOrphanOfflineSidecars() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let m1 = makeMovieItem(id: "mv-orphan-fail", name: "Orphan Fail Movie")
        let r1 = makeResource(itemId: m1.id, sourceId: "src-of1")
        let key1 = DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: m1.id, mediaSourceId: "src-of1")
        let layout1 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: m1, seriesItem: nil, mediaSource: r1.mediaSource, streamURL: r1.streamURL)

        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: m1,
            resource: r1,
            title: m1.name,
            subtitle: nil,
            posterURLString: nil
        )
        DonbyDownloadManager.shared.pauseAllDownloads()

        // Seed sidecar/poster/thumb without video file and seed a partial chunk in ChunkStore
        try FileManager.default.createDirectory(at: layout1.itemFolderURL, withIntermediateDirectories: true)
        try Data("poster".utf8).write(to: layout1.primaryPosterFileURL, options: .atomic)
        try Data("thumb".utf8).write(to: layout1.thumbFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
            assetKey: key1,
            server: server,
            item: m1,
            mediaSource: r1.mediaSource,
            layout: layout1,
            subtitles: []
        )
        let store1 = try #require(DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key1))
        store1.storeChunk(index: 0, data: Data(repeating: 0x11, count: 1024), cacheInMemory: false)
        store1.flushMeta()

        DonbyDownloadManager.shared.markFailed(assetKey: key1, message: "network failed")
        DonbyDownloadManager.shared.clearFailedDownloads()

        // Orphan ~/Movies/Donby folder & sidecar must be pruned, while unpinned ChunkStore cache remains intact
        #expect(!FileManager.default.fileExists(atPath: layout1.itemFolderURL.path))
        #expect(!FileManager.default.fileExists(atPath: layout1.metadataFileURL.path))
        let unpinnedStore1 = DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key1)
        #expect(unpinnedStore1 != nil)
        #expect(unpinnedStore1?.currentMeta().pinned == false)

        // Same check for removeDownload(..., deleteCachedData: false) on an incomplete paused task
        let m2 = makeMovieItem(id: "mv-orphan-rm", name: "Orphan Remove Movie")
        let r2 = makeResource(itemId: m2.id, sourceId: "src-or2")
        let key2 = DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: m2.id, mediaSourceId: "src-or2")
        let layout2 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: m2, seriesItem: nil, mediaSource: r2.mediaSource, streamURL: r2.streamURL)
        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: m2,
            resource: r2,
            title: m2.name,
            subtitle: nil,
            posterURLString: nil
        )
        DonbyDownloadManager.shared.pauseAllDownloads()
        try FileManager.default.createDirectory(at: layout2.itemFolderURL, withIntermediateDirectories: true)
        try Data("poster".utf8).write(to: layout2.primaryPosterFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
            assetKey: key2,
            server: server,
            item: m2,
            mediaSource: r2.mediaSource,
            layout: layout2,
            subtitles: []
        )
        DonbyDownloadManager.shared.removeDownload(assetKey: key2, deleteCachedData: false)
        #expect(!FileManager.default.fileExists(atPath: layout2.itemFolderURL.path))
        #expect(DonbyTurboCacheEngine.shared.existingStoreIfPresent(for: key2)?.currentMeta().pinned == false)
    }

    @Test @MainActor func clearCompletedDownloadsHidesValidAndPrunesMissing() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let validMovie = makeMovieItem(id: "mv-valid", name: "Valid Movie")
        let validRes = makeResource(itemId: validMovie.id, sourceId: "src-valid")
        let validLayout = DonbyOfflineLibraryStorage.makeLayoutPaths(
            item: validMovie,
            seriesItem: nil,
            mediaSource: validRes.mediaSource,
            streamURL: validRes.streamURL
        )
        try FileManager.default.createDirectory(at: validLayout.itemFolderURL, withIntermediateDirectories: true)
        try Data("valid-video".utf8).write(to: validLayout.videoFileURL, options: .atomic)
        let validKey = DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: validMovie.id, mediaSourceId: validRes.mediaSource.id)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: validKey, server: server, item: validMovie, mediaSource: validRes.mediaSource, layout: validLayout, subtitles: [])

        let missingMovie = makeMovieItem(id: "mv-missing", name: "Missing Movie")
        let missingRes = makeResource(itemId: missingMovie.id, sourceId: "src-missing")
        let missingLayout = DonbyOfflineLibraryStorage.makeLayoutPaths(
            item: missingMovie,
            seriesItem: nil,
            mediaSource: missingRes.mediaSource,
            streamURL: missingRes.streamURL
        )
        try FileManager.default.createDirectory(at: missingLayout.itemFolderURL, withIntermediateDirectories: true)
        try Data("temp-video".utf8).write(to: missingLayout.videoFileURL, options: .atomic)
        let missingKey = DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: missingMovie.id, mediaSourceId: missingRes.mediaSource.id)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: missingKey, server: server, item: missingMovie, mediaSource: missingRes.mediaSource, layout: missingLayout, subtitles: [])

        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: validMovie,
            resource: validRes,
            title: validMovie.name,
            subtitle: nil,
            posterURLString: nil
        )
        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: missingMovie,
            resource: missingRes,
            title: missingMovie.name,
            subtitle: nil,
            posterURLString: nil
        )

        // Delete missingMovie file before clearing completed queue
        try FileManager.default.removeItem(at: missingLayout.videoFileURL)
        DonbyDownloadManager.shared.clearCompletedDownloads(deleteFiles: false)

        let validEntry = try #require(DonbyDownloadManager.shared.entry(forItemId: validMovie.id))
        #expect(validEntry.isHiddenFromQueue == true)
        #expect(DonbyDownloadManager.shared.entry(forItemId: missingMovie.id) == nil)
        #expect(DonbyDownloadManager.shared.statusIndex.isItemDownloaded(validMovie))
        #expect(DonbyDownloadManager.shared.completedEntry(for: validMovie.id) != nil)
        #expect(FileManager.default.fileExists(atPath: validLayout.videoFileURL.path))

        DonbyDownloadManager.shared.clearCompletedDownloads(deleteFiles: true)
        #expect(DonbyDownloadManager.shared.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: validLayout.videoFileURL.path))
    }

    @Test @MainActor func offlineSeriesOrderingArtworkAndSingleEpisodeIsolation() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let seriesId = "series-order-1"
        let seriesItem = EmbyItem(id: seriesId, name: "Ordered Show", type: "Series", productionYear: 2024)
        let s0e1 = makeEpisodeItem(id: "ep-s0e1", name: "OVA", seriesId: seriesId, seriesName: "Ordered Show", season: 0, episode: 1)
        let s1e2 = makeEpisodeItem(id: "ep-s1e2", name: "Second", seriesId: seriesId, seriesName: "Ordered Show", season: 1, episode: 2)
        let s1e1 = makeEpisodeItem(id: "ep-s1e1", name: "First", seriesId: seriesId, seriesName: "Ordered Show", season: 1, episode: 1)
        let s2e1 = makeEpisodeItem(id: "ep-s2e1", name: "Season2Start", seriesId: seriesId, seriesName: "Ordered Show", season: 2, episode: 1)

        for ep in [s0e1, s1e2, s1e1, s2e1] {
            let res = makeResource(itemId: ep.id, sourceId: "src-\(ep.id)")
            let layout = DonbyOfflineLibraryStorage.makeLayoutPaths(
                item: ep,
                seriesItem: seriesItem,
                mediaSource: res.mediaSource,
                streamURL: res.streamURL
            )
            try FileManager.default.createDirectory(at: layout.itemFolderURL, withIntermediateDirectories: true)
            try Data("ep-data".utf8).write(to: layout.videoFileURL, options: .atomic)
            try Data("thumb".utf8).write(to: layout.thumbFileURL, options: .atomic)
            if ep.parentIndexNumber == 1, let sp = layout.seasonPosterFileURL {
                try Data("season1-poster".utf8).write(to: sp, options: .atomic)
            }
            if let sm = layout.seriesMetadataFileURL, !FileManager.default.fileExists(atPath: sm.path) {
                let seriesSidecar = OfflineSeriesSidecar(serverId: server.id, serverName: server.name, seriesItem: seriesItem)
                try JSONEncoder().encode(seriesSidecar).write(to: sm, options: .atomic)
            }
            DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(
                assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: ep.id, mediaSourceId: res.mediaSource.id),
                server: server,
                item: ep,
                mediaSource: res.mediaSource,
                layout: layout,
                subtitles: []
            )
            _ = DonbyDownloadManager.shared.enqueueDownload(
                server: server,
                item: ep,
                seriesItem: seriesItem,
                resource: res,
                title: ep.name,
                subtitle: nil,
                posterURLString: nil
            )
        }

        let groups = DonbyOfflineLibraryStorage.scanOfflineLibrary(entries: DonbyDownloadManager.shared.entries)
        #expect(groups.count == 1)
        let group = try #require(groups.first)
        #expect(group.sortedSeasonNumbers == [1, 2, 0])
        #expect(group.seasonItems.map(\.indexNumber) == [1, 2, 0])
        #expect(group.episodesBySeason[1]?.map(\.id) == ["ep-s1e1", "ep-s1e2"])
        #expect(group.seasonItems.first?.uhdPosterURL?.hasSuffix("Season%2001/poster.jpg") == true)

        let ep1Item = try #require(group.episodesBySeason[1]?.first(where: { $0.id == "ep-s1e1" }))
        let ep2Item = try #require(group.episodesBySeason[1]?.first(where: { $0.id == "ep-s1e2" }))
        let ep1Path = try #require(ep1Item.mediaSources?.first?.path)
        let ep2Path = try #require(ep2Item.mediaSources?.first?.path)

        DonbyDownloadManager.shared.removeOfflineEpisode(ep1Item, in: group)
        #expect(!FileManager.default.fileExists(atPath: ep1Path))
        #expect(FileManager.default.fileExists(atPath: ep2Path))
        #expect(DonbyDownloadManager.shared.entry(forItemId: "ep-s1e1") == nil)
        #expect(DonbyDownloadManager.shared.entry(forItemId: "ep-s1e2") != nil)

        // Removing the whole group deletes remaining season folders and series directory cleanly
        DonbyDownloadManager.shared.removeOfflineGroup(group)
        #expect(DonbyDownloadManager.shared.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: group.folderURL.path))
    }

    @Test @MainActor func batchQueueControlsAndUnwatchResetsProgressPercentage() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let m1 = makeMovieItem(id: "mv-batch-1", name: "Batch One")
        let r1 = makeResource(itemId: m1.id, sourceId: "src-b1")

        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server,
            item: m1,
            resource: r1,
            title: m1.name,
            subtitle: nil,
            posterURLString: nil
        )
        DonbyDownloadManager.shared.pauseAllDownloads()
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.status == .paused)

        DonbyDownloadManager.shared.updateOfflinePlaybackProgress(
            itemId: m1.id,
            played: true,
            positionSeconds: 100,
            durationSeconds: 100,
            persistDiskNow: false
        )
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.itemSnapshot.userData?.played == true)
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.itemSnapshot.userData?.playedPercentage == 100.0)

        DonbyDownloadManager.shared.updateOfflinePlaybackProgress(
            itemId: m1.id,
            played: false,
            positionSeconds: 0,
            durationSeconds: nil,
            persistDiskNow: false
        )
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.itemSnapshot.userData?.played == false)
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.itemSnapshot.userData?.playedPercentage == 0.0)

        DonbyDownloadManager.shared.markFailed(
            assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: m1.id, mediaSourceId: "src-b1"),
            message: "simulated error"
        )
        #expect(DonbyDownloadManager.shared.entry(forItemId: m1.id)?.status == .failed)
        DonbyDownloadManager.shared.clearFailedDownloads()
        #expect(DonbyDownloadManager.shared.entries.isEmpty)
    }

    @Test func crossServerOwnershipResolverPreventsUHDAndEmbyMismatch() throws {
        let uhdServer = EmbyServerConfig(
            id: UUID(uuidString: "12FC60A8-246C-4538-9FD9-EFFBFCD043E9")!,
            name: "UHDNow",
            type: .uhdNative,
            host: "api.example.test",
            username: "uhd-user",
            accessToken: "uhd-tok",
            userId: "01JUSERULID000000000000001",
            serverId: "uhd-remote-16chr"
        )
        let embyServer = EmbyServerConfig(
            id: UUID(uuidString: "45D2A3BF-B847-4ADA-8ABA-3DF97CB717F6")!,
            name: "Emby",
            type: .emby,
            host: "emby.example.com",
            username: "emby-user",
            accessToken: "emby-tok",
            userId: "2e7a788bdc6b4b08adca1044d0876004",
            serverId: "99887766554433221100aabbccddeeff"
        )
        let servers = [uhdServer, embyServer]

        // 1. DetailView / item.serverId routes UHD item to UHDNow even when activeServer is Emby
        let byRemoteTag = EmbyServerOwnershipResolver.resolveServer(
            servers: servers,
            itemServerId: "uhd-remote-16chr",
            itemId: "01M8XCHYK32V9JW0K5FPGTGCSS",
            activeServerId: embyServer.id
        )
        #expect(byRemoteTag?.id == uhdServer.id)

        // 2. Canonical UUID server tag (when remote serverId is empty) also resolves UHDNow
        let emptyTagUHD = EmbyServerConfig(
            id: uhdServer.id,
            name: "UHDNow",
            type: .uhdNative,
            host: "api.example.test",
            username: "uhd-user"
        )
        #expect(emptyTagUHD.canonicalServerTag == uhdServer.id.uuidString)
        let stampedItem = EmbyItem(id: "01M8XCHYK32V9JW0K5FPGTGCSS", name: "Night Driver")
            .withServerIdFallback(emptyTagUHD.canonicalServerTag)
        let byUUIDTag = EmbyServerOwnershipResolver.resolveServer(
            servers: [emptyTagUHD, embyServer],
            itemServerId: stampedItem.serverId,
            itemId: stampedItem.id,
            activeServerId: embyServer.id
        )
        #expect(byUUIDTag?.id == uhdServer.id)

        // 3. Offline / cached serverId beats unrelated activeServer, and deleted offline server does not leak to Emby
        let byOffline = EmbyServerOwnershipResolver.resolveServer(
            servers: servers,
            offlineServerId: uhdServer.id,
            activeServerId: embyServer.id
        )
        #expect(byOffline?.id == uhdServer.id)

        let deletedOfflineId = UUID()
        let noLeakWhenDeleted = EmbyServerOwnershipResolver.resolveServer(
            servers: [embyServer],
            itemId: "custom-non-ulid-item",
            offlineServerId: deletedOfflineId,
            activeServerId: embyServer.id,
            allowUnrelatedActiveFallback: false
        )
        #expect(noLeakWhenDeleted == nil)

        // 4. Legacy serverId-less 26-char 01... ULID disambiguates to UHDNow; numeric Emby ID disambiguates to Emby
        let ulidResolved = EmbyServerOwnershipResolver.resolveServer(
            servers: servers,
            itemId: "01M8XCHYK32V9JW0K5FPGTGCSS",
            activeServerId: embyServer.id
        )
        #expect(ulidResolved?.id == uhdServer.id)

        let numericResolved = EmbyServerOwnershipResolver.resolveServer(
            servers: servers,
            itemId: "326635",
            activeServerId: uhdServer.id
        )
        #expect(numericResolved?.id == embyServer.id)

        // 5. WatchRecordItem preserves serverId and decodes legacy payloads missing serverId
        let legacyJSON = Data("""
        {"id":"emby:01M8XCHYK32V9JW0K5FPGTGCSS","title":"Night Driver","positionSeconds":120,"durationSeconds":3600,"lastWatchedAt":0,"sourceType":"Emby","embyItemId":"01M8XCHYK32V9JW0K5FPGTGCSS"}
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(WatchRecordItem.self, from: legacyJSON)
        #expect(legacyDecoded.serverId == nil)
        #expect(legacyDecoded.embyItemId == "01M8XCHYK32V9JW0K5FPGTGCSS")

        let modernRecord = WatchRecordItem(
            id: "emby:01M8XCHYK32V9JW0K5FPGTGCSS",
            title: "Night Driver",
            positionSeconds: 240,
            durationSeconds: 3600,
            sourceType: "Emby",
            embyItemId: "01M8XCHYK32V9JW0K5FPGTGCSS",
            serverId: uhdServer.id
        )
        let encoded = try JSONEncoder().encode(modernRecord)
        let roundTrip = try JSONDecoder().decode(WatchRecordItem.self, from: encoded)
        #expect(roundTrip.serverId == uhdServer.id)
    }

    @Test func reconcileOrphanPinnedAndPhysicalDiskAccounting() throws {
        let fm = FileManager.default
        let root = DonbyTurboCacheEngine.shared.cacheRootDirectory
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let suffix = UUID().uuidString.prefix(8)
        let orphanKey = "test_orphan_pinned_\(suffix)"
        let validKey = "test_valid_pinned_\(suffix)"
        let staleMetaKey = "test_stale_meta_unpinned_\(suffix)"

        let orphanDir = root.appendingPathComponent(orphanKey, isDirectory: true)
        let validDir = root.appendingPathComponent(validKey, isDirectory: true)
        let staleMetaDir = root.appendingPathComponent(staleMetaKey, isDirectory: true)
        defer {
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: orphanKey, forceIncludePinned: true)
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: validKey, forceIncludePinned: true)
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: staleMetaKey, forceIncludePinned: true)
        }

        try fm.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: validDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: staleMetaDir, withIntermediateDirectories: true)

        let payload = Data(repeating: 0xAB, count: 2 * 1024 * 1024) // 2 MiB actual physical blocks
        try payload.write(to: orphanDir.appendingPathComponent("media.bin"))
        try payload.write(to: validDir.appendingPathComponent("media.bin"))
        try payload.write(to: staleMetaDir.appendingPathComponent("media.bin"))

        let encoder = JSONEncoder()
        let orphanMeta = ChunkStoreMeta(assetKey: orphanKey, totalSize: Int64(payload.count), pinned: true)
        let validMeta = ChunkStoreMeta(assetKey: validKey, totalSize: Int64(payload.count), pinned: true)
        // Simulate Architecture 2A lag: meta.json has empty completedChunks while media.bin holds 2 MiB on disk.
        let staleMeta = ChunkStoreMeta(assetKey: staleMetaKey, totalSize: Int64(payload.count), completedChunks: [], pinned: false)

        try encoder.encode(orphanMeta).write(to: orphanDir.appendingPathComponent("meta.json"))
        try encoder.encode(validMeta).write(to: validDir.appendingPathComponent("meta.json"))
        try encoder.encode(staleMeta).write(to: staleMetaDir.appendingPathComponent("meta.json"))

        // 1. Orphan pinned directory must be removed while valid pinned directory survives
        let reconciled = DonbyTurboCacheEngine.shared.reconcileOrphanPinnedAssets(validPinnedAssetKeys: [validKey])
        #expect(reconciled.removedCount >= 1)
        #expect(reconciled.freedBytes >= 1_500_000)
        #expect(!fm.fileExists(atPath: orphanDir.path))
        #expect(fm.fileExists(atPath: validDir.path))

        // 2. Physical disk usage must reflect real media.bin blocks even when meta.completedChunks is empty
        let usage = DonbyTurboCacheEngine.shared.calculateDiskUsage()
        #expect(usage.unpinnedCacheBytes >= 1_500_000)
    }

    @Test @MainActor func seriesNextEpisodeSelectionSkipsDownloadedAndQueuedEpisodes() async throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let seriesId = "series-multi-dl-1"
        let seriesName = "Multi Episode Show"
        let s00e01 = makeEpisodeItem(id: "ep-s00e01", name: "Special", seriesId: seriesId, seriesName: seriesName, season: 0, episode: 1)
        let e1 = makeEpisodeItem(id: "ep-s01e01", name: "Ep 1", seriesId: seriesId, seriesName: seriesName, season: 1, episode: 1)
        let e2 = makeEpisodeItem(id: "ep-s01e02", name: "Ep 2", seriesId: seriesId, seriesName: seriesName, season: 1, episode: 2)
        let e3 = makeEpisodeItem(id: "ep-s01e03", name: "Ep 3", seriesId: seriesId, seriesName: seriesName, season: 1, episode: 3)
        let allEps = [s00e01, e3, e1, e2]

        let isActiveOrDone: (EmbyItem) -> Bool = { ep in
            DonbyDownloadManager.shared.isItemDownloadedOrActive(itemId: ep.id, serverId: server.id)
        }

        // 1. Fresh series prefers regular season S01E01 over Specials S00E01
        let pick1 = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(from: allEps, isDownloadedOrActive: isActiveOrDone)
        #expect(pick1?.id == e1.id)

        // 2. Mark E1 as completed on disk -> next selection MUST advance to E2 (not E1 again)
        let r1 = makeResource(itemId: e1.id, sourceId: "src-e1")
        let l1 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: e1, seriesItem: nil, mediaSource: r1.mediaSource, streamURL: r1.streamURL)
        try FileManager.default.createDirectory(at: l1.itemFolderURL, withIntermediateDirectories: true)
        try Data("e1-bytes".utf8).write(to: l1.videoFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: e1.id, mediaSourceId: r1.mediaSource.id), server: server, item: e1, mediaSource: r1.mediaSource, layout: l1, subtitles: [])
        let o1 = DonbyDownloadManager.shared.enqueueDownload(
            server: server, item: e1, resource: r1, title: seriesName, subtitle: "S01E01", posterURLString: nil
        )
        #expect(o1 == .alreadyCompleted)
        #expect(DonbyDownloadManager.shared.isItemDownloadedOrActive(itemId: e1.id, serverId: server.id))

        let pick2 = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(from: allEps, isDownloadedOrActive: isActiveOrDone)
        #expect(pick2?.id == e2.id)
        let focusPick2 = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: [e1, e2, e3], preferredFocusId: e1.id, isDownloadedOrActive: isActiveOrDone
        )
        #expect(focusPick2?.id == e2.id)

        // 3. Clearing completed queue hides E1 from queue UI, but disk file still counts as downloaded
        DonbyDownloadManager.shared.clearCompletedDownloads()
        #expect(DonbyDownloadManager.shared.isItemDownloadedOrActive(itemId: e1.id, serverId: server.id))
        let pickAfterClear = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(from: [e1, e2, e3], isDownloadedOrActive: isActiveOrDone)
        #expect(pickAfterClear?.id == e2.id)

        // 4. Pause E2 -> paused entry is NOT skipped so clicking download resumes E2; queued E2 IS skipped to E3
        let r2 = makeResource(itemId: e2.id, sourceId: "src-e2")
        let o2 = DonbyDownloadManager.shared.enqueueDownload(
            server: server, item: e2, resource: r2, title: seriesName, subtitle: "S01E02", posterURLString: nil
        )
        #expect(o2 == .queued)
        let pickWhileE2Queued = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: [e1, e2, e3], preferredFocusId: e1.id, isDownloadedOrActive: isActiveOrDone
        )
        #expect(pickWhileE2Queued?.id == e3.id)

        DonbyDownloadManager.shared.pauseAllDownloads()
        let pickWhileE2Paused = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: [e1, e2, e3], preferredFocusId: e1.id, isDownloadedOrActive: isActiveOrDone
        )
        #expect(pickWhileE2Paused?.id == e2.id)

        // 5. Focused E3 wraps around to E2 when E3 is completed
        let r3 = makeResource(itemId: e3.id, sourceId: "src-e3")
        let l3 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: e3, seriesItem: nil, mediaSource: r3.mediaSource, streamURL: r3.streamURL)
        try FileManager.default.createDirectory(at: l3.itemFolderURL, withIntermediateDirectories: true)
        try Data("e3-bytes".utf8).write(to: l3.videoFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: e3.id, mediaSourceId: r3.mediaSource.id), server: server, item: e3, mediaSource: r3.mediaSource, layout: l3, subtitles: [])
        _ = DonbyDownloadManager.shared.enqueueDownload(
            server: server, item: e3, resource: r3, title: seriesName, subtitle: "S01E03", posterURLString: nil
        )
        let wrapPick = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: [e1, e2, e3], preferredFocusId: e3.id, isDownloadedOrActive: isActiveOrDone
        )
        #expect(wrapPick?.id == e2.id)

        // 6. When E1 backing file is deleted externally, E1 becomes downloadable again
        try FileManager.default.removeItem(at: l1.videoFileURL)
        await DonbyDownloadManager.shared.reconcilePlayableFilesAsync()
        #expect(!DonbyDownloadManager.shared.isItemDownloadedOrActive(itemId: e1.id, serverId: server.id))
        let pickAfterExternalDelete = DonbyOfflineLibraryStorage.selectNextSeriesEpisode(
            from: [e1, e2, e3], preferredFocusId: e1.id, isDownloadedOrActive: isActiveOrDone
        )
        #expect(pickAfterExternalDelete?.id == e1.id)
    }

    @Test @MainActor func multiEpisodeDownloadAvoidsLongTitleAndMissingIndexPathCollisions() throws {
        resetDownloadManager()
        defer { resetDownloadManager() }

        let server = makeTestServer()
        let longTitle = String(repeating: "UltraLongSeriesName", count: 8) // 152 chars > 120-char filename cap
        let longSeries = EmbyItem(id: "series-long-1", name: longTitle, type: "Series", productionYear: 2025)
        let longEp1 = makeEpisodeItem(id: "long-ep-1", name: "Opening", seriesId: longSeries.id, seriesName: longTitle, season: 1, episode: 1)
        let longEp2 = makeEpisodeItem(id: "long-ep-2", name: "Opening", seriesId: longSeries.id, seriesName: longTitle, season: 1, episode: 2)

        let res1 = makeResource(itemId: longEp1.id, sourceId: "src-l1")
        let res2 = makeResource(itemId: longEp2.id, sourceId: "src-l2")
        let layout1 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: longEp1, seriesItem: longSeries, mediaSource: res1.mediaSource, streamURL: res1.streamURL)
        let layout2 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: longEp2, seriesItem: longSeries, mediaSource: res2.mediaSource, streamURL: res2.streamURL)
        #expect(layout1.videoFileURL.path != layout2.videoFileURL.path)
        #expect(layout1.videoFileURL.lastPathComponent.contains("S01E01"))
        #expect(layout2.videoFileURL.lastPathComponent.contains("S01E02"))

        // Enqueue E1 as completed on disk, then E2 MUST enqueue cleanly instead of falsely returning .alreadyCompleted
        try FileManager.default.createDirectory(at: layout1.itemFolderURL, withIntermediateDirectories: true)
        try Data("ep1".utf8).write(to: layout1.videoFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: longEp1.id, mediaSourceId: res1.mediaSource.id), server: server, item: longEp1, mediaSource: res1.mediaSource, layout: layout1, subtitles: [])
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: longEp1, seriesItem: longSeries, resource: res1, title: longTitle, subtitle: "S01E01", posterURLString: nil) == .alreadyCompleted)
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: longEp2, seriesItem: longSeries, resource: res2, title: longTitle, subtitle: "S01E02", posterURLString: nil) == .queued)
        DonbyDownloadManager.shared.pauseAllDownloads()

        // Missing indexNumber (nil) + identical episode title: E1 and E2 share base path -> E2 must disambiguate
        let unnumberedSeries = EmbyItem(id: "series-unnum-1", name: "Unnumbered Drama", type: "Series", productionYear: 2025)
        let uEp1 = EmbyItem(id: "unnum-ep-aaa111", name: "Episode", type: "Episode", container: "mkv", seriesId: unnumberedSeries.id, seriesName: unnumberedSeries.name, indexNumber: nil, parentIndexNumber: 1)
        let uEp2 = EmbyItem(id: "unnum-ep-bbb222", name: "Episode", type: "Episode", container: "mkv", seriesId: unnumberedSeries.id, seriesName: unnumberedSeries.name, indexNumber: nil, parentIndexNumber: 1)
        let uRes1 = makeResource(itemId: uEp1.id, sourceId: "src-u1"), uRes2 = makeResource(itemId: uEp2.id, sourceId: "src-u2")
        let uLayout1 = DonbyOfflineLibraryStorage.makeLayoutPaths(item: uEp1, seriesItem: unnumberedSeries, mediaSource: uRes1.mediaSource, streamURL: uRes1.streamURL)
        try FileManager.default.createDirectory(at: uLayout1.itemFolderURL, withIntermediateDirectories: true)
        try Data("u-ep1".utf8).write(to: uLayout1.videoFileURL, options: .atomic)
        DonbyOfflineLibraryStorage.writeEpisodeOrMovieSidecar(assetKey: DonbyTurboCacheEngine.makeAssetKey(serverId: server.id, itemId: uEp1.id, mediaSourceId: uRes1.mediaSource.id), server: server, item: uEp1, mediaSource: uRes1.mediaSource, layout: uLayout1, subtitles: [])
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: uEp1, seriesItem: unnumberedSeries, resource: uRes1, title: unnumberedSeries.name, subtitle: nil, posterURLString: nil) == .alreadyCompleted)
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: uEp2, seriesItem: unnumberedSeries, resource: uRes2, title: unnumberedSeries.name, subtitle: nil, posterURLString: nil) == .queued)
        DonbyDownloadManager.shared.pauseAllDownloads()

        let entry1 = try #require(DonbyDownloadManager.shared.entry(forItemId: uEp1.id, serverId: server.id))
        let entry2 = try #require(DonbyDownloadManager.shared.entry(forItemId: uEp2.id, serverId: server.id))
        #expect(entry1.localVideoFilePath != entry2.localVideoFilePath)

        // Materialize E2 at its disambiguated path -> re-enqueuing E2 now accurately reports .alreadyCompleted
        let path2 = try #require(entry2.localVideoFilePath)
        try Data("u-ep2".utf8).write(to: URL(fileURLWithPath: path2), options: .atomic)
        DonbyDownloadManager.shared.markCompleted(assetKey: entry2.assetKey, totalBytes: 5)
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: uEp2, seriesItem: unnumberedSeries, resource: uRes2, title: unnumberedSeries.name, subtitle: nil, posterURLString: nil) == .alreadyCompleted)

        // Pre-existing unmanaged video without .meta.json sidecar must NOT be claimed as .alreadyCompleted
        let um = makeMovieItem(id: "mv-unmanaged", name: "Unmanaged Movie")
        let ur = makeResource(itemId: um.id, sourceId: "src-um")
        let ul = DonbyOfflineLibraryStorage.makeLayoutPaths(item: um, seriesItem: nil, mediaSource: ur.mediaSource, streamURL: ur.streamURL)
        try FileManager.default.createDirectory(at: ul.itemFolderURL, withIntermediateDirectories: true)
        try Data("user-video".utf8).write(to: ul.videoFileURL, options: .atomic)
        #expect(DonbyDownloadManager.shared.enqueueDownload(server: server, item: um, resource: ur, title: um.name, subtitle: nil, posterURLString: nil) == .queued)
        DonbyDownloadManager.shared.pauseAllDownloads()
        let umEntry = try #require(DonbyDownloadManager.shared.entry(forItemId: um.id, serverId: server.id))
        #expect(umEntry.localVideoFilePath != ul.videoFileURL.path && FileManager.default.fileExists(atPath: ul.videoFileURL.path))
    }

    @Test func materializeAtomicallyRejectsShortFileAndPreservesExistingDestination() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-mat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dst = dir.appendingPathComponent("movie.mkv")
        let shortSrc = dir.appendingPathComponent("short.bin")
        let original = Data("existing-good-video".utf8)
        try original.write(to: dst)
        try Data("12345".utf8).write(to: shortSrc)

        #expect(throws: (any Error).self) {
            try DonbyDownloadManager.materializeFileAtomically(from: shortSrc, to: dst, copyInsteadOfMove: false, expectedSize: 100)
        }
        #expect((try? Data(contentsOf: dst)) == original)
        #expect(FileManager.default.fileExists(atPath: shortSrc.path))

        let bigSrc = dir.appendingPathComponent("big.bin")
        try Data("0123456789EXTRA".utf8).write(to: bigSrc)
        try DonbyDownloadManager.materializeFileAtomically(from: bigSrc, to: dst, copyInsteadOfMove: true, expectedSize: 10)
        #expect((try? Data(contentsOf: dst)) == Data("0123456789".utf8))
        #expect(FileManager.default.fileExists(atPath: bigSrc.path))

        try DonbyDownloadManager.materializeFileAtomically(from: bigSrc, to: dst, copyInsteadOfMove: false, expectedSize: 15)
        #expect((try? Data(contentsOf: dst)) == Data("0123456789EXTRA".utf8))
        #expect(!FileManager.default.fileExists(atPath: bigSrc.path))
    }

    @Test func hostScopedHeadersStripsAuthForThirdPartyHosts() {
        let headers = [
            "Authorization": "Bearer secret",
            "X-Emby-Authorization": "MediaBrowser Token=\"tok\"",
            "X-Emby-Token": "tok",
            "x-mediabrowser-token": "tok2",
            "Cookie": "sid=abc",
            "Proxy-Authorization": "Basic xyz",
            "User-Agent": "Donby/Test"
        ]
        let sameHost = CrossHostAuthRedirectPolicy.hostScopedHeaders(
            headers, for: URL(string: "https://EMBY.EXAMPLE.COM/sub.srt")!, serverHost: "emby.example.com"
        )
        #expect(sameHost.count == headers.count)

        let thirdParty = CrossHostAuthRedirectPolicy.hostScopedHeaders(
            headers, for: URL(string: "https://cdn.thirdparty.test/sub.srt")!, serverHost: "emby.example.com"
        )
        #expect(thirdParty == ["User-Agent": "Donby/Test"])
    }
}
