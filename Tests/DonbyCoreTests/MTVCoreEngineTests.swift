import Foundation
import Testing
@testable import DonbyCore

#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
@testable import DonbyMTVModule

private struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private struct MockMTVProvider: DonbyMTVSourceCatalogProvider {
    let sourceKind: MTVSourceKind
    let sources: [MTVSourceDescriptor]
    let itemsBySourceId: [String: [MTVMediaItem]]
    let errorBySourceId: [String: Error]
    let capturedPartitions: (@Sendable (String, Set<String>?) -> Void)?

    init(
        sourceKind: MTVSourceKind,
        sources: [MTVSourceDescriptor],
        itemsBySourceId: [String: [MTVMediaItem]] = [:],
        errorBySourceId: [String: Error] = [:],
        capturedPartitions: (@Sendable (String, Set<String>?) -> Void)? = nil
    ) {
        self.sourceKind = sourceKind
        self.sources = sources
        self.itemsBySourceId = itemsBySourceId
        self.errorBySourceId = errorBySourceId
        self.capturedPartitions = capturedPartitions
    }

    func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        sources
    }

    func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        capturedPartitions?(source.id, selectedPartitionIds)
        if let err = errorBySourceId[source.id] {
            throw err
        }
        return itemsBySourceId[source.id] ?? []
    }

    func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        nil
    }
}

private final class PartitionCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: Set<String>?] = [:]

    func record(sourceId: String, partitions: Set<String>?) {
        lock.lock()
        records[sourceId] = partitions
        lock.unlock()
    }

    func value(for sourceId: String) -> Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        return records[sourceId] ?? nil
    }
}

@Suite("MTVCoreEngineTests", .serialized)
struct MTVCoreEngineTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.don.Donby.tests.mtv.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-mtv-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeItem(
        id: String,
        sourceId: String,
        sourceKind: MTVSourceKind,
        sourceName: String = "Test Source",
        contentKind: MTVContentKind = .concert,
        title: String,
        artist: String,
        album: String? = nil,
        year: Int? = 2024,
        durationSeconds: Double? = 3600,
        artworkURL: String? = nil,
        backdropURL: String? = nil,
        qualityBadge: String? = nil,
        chapters: [MTVChapterTrack] = [],
        streamURL: String? = "https://example.invalid/stream.mkv"
    ) -> MTVMediaItem {
        MTVMediaItem(
            id: id,
            sourceId: sourceId,
            sourceKind: sourceKind,
            sourceName: sourceName,
            contentKind: contentKind,
            title: title,
            artist: artist,
            album: album,
            year: year,
            durationSeconds: durationSeconds,
            artworkURL: artworkURL,
            backdropURL: backdropURL,
            qualityBadge: qualityBadge,
            chapters: chapters,
            playbackHint: MTVPlaybackHint(streamURLString: streamURL)
        )
    }

    // MARK: - 1. Settings Store & Module Lifecycle

    @Test("MTVModuleSettingsStore persists all 6 keys in isolated UserDefaults and resets cleanly")
    func settingsStorePersistenceAndReset() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MTVModuleSettingsStore(defaults: defaults)

        // Verify defaults
        #expect(store.isEnabled == true)
        #expect(store.aggregateServers == true)
        #expect(store.disabledSourceIds.isEmpty)
        #expect(store.uhdCustomPartitions.isEmpty)
        #expect(store.localMusicFolders.isEmpty)
        #expect(store.selectedSingleSourceId == nil)

        // Mutate every persisted key
        store.isEnabled = false
        store.aggregateServers = false
        store.setSourceEnabled("emby-1", enabled: false)
        store.setSourceEnabled("webdav-2", enabled: false)
        store.setSourceEnabled("emby-1", enabled: true)
        store.setCustomPartitionIds(["concert-4k", "live-hd", "concert-4k"], for: "uhd-server-a")
        store.addLocalMusicFolder("/Music/Concerts")
        store.addLocalMusicFolder("/Music/FLAC")
        store.addLocalMusicFolder("/Music/Concerts")
        store.selectedSingleSourceId = "  uhd-server-a  "

        // Re-read from a brand-new store instance sharing the same UserDefaults
        let reloaded = MTVModuleSettingsStore(defaults: defaults)
        #expect(reloaded.isEnabled == false)
        #expect(reloaded.aggregateServers == false)
        #expect(reloaded.disabledSourceIds == Set(["webdav-2"]))
        #expect(reloaded.isSourceEnabled("emby-1") == true)
        #expect(reloaded.isSourceEnabled("webdav-2") == false)
        #expect(reloaded.uhdCustomPartitions == ["uhd-server-a": ["concert-4k", "live-hd"]])
        #expect(reloaded.customPartitionIds(for: "uhd-server-a") == Set(["concert-4k", "live-hd"]))
        #expect(reloaded.localMusicFolders == ["/Music/Concerts", "/Music/FLAC"])
        #expect(reloaded.selectedSingleSourceId == "uhd-server-a")

        // Verify removal helpers
        reloaded.removeLocalMusicFolder("/Music/Concerts")
        #expect(reloaded.localMusicFolders == ["/Music/FLAC"])
        reloaded.setCustomPartitionIds([], for: "uhd-server-a")
        #expect(reloaded.uhdCustomPartitions.isEmpty)

        // Verify exact UserDefaults key names
        #expect(defaults.object(forKey: DonbyMTVModule.enabledDefaultsKey) as? Bool == false)
        #expect(defaults.object(forKey: DonbyMTVModule.aggregateServersDefaultsKey) as? Bool == false)
        #expect(defaults.string(forKey: DonbyMTVModule.selectedSingleSourceIdDefaultsKey) == "uhd-server-a")

        // Reset back to defaults
        reloaded.resetToDefaults()
        let afterReset = reloaded.snapshot()
        #expect(afterReset == MTVModuleSettingsSnapshot())
    }

    @Test("DonbyMTVModule install and uninstall manage provider registration cleanly")
    func moduleInstallUninstallLifecycle() {
        let previousProviders = DonbyMTVSourceRegistry.shared.allProviders()
        defer {
            DonbyMTVModule.uninstall()
            for p in previousProviders {
                DonbyMTVSourceRegistry.shared.register(p)
            }
        }

        DonbyMTVModule.uninstall()
        #expect(DonbyMTVModule.isInstalled == false)
        #expect(DonbyMTVSourceRegistry.shared.allProviders().isEmpty)

        let embyProvider = MockMTVProvider(sourceKind: .emby, sources: [])
        let localProvider = MockMTVProvider(sourceKind: .local, sources: [])
        DonbyMTVModule.install(providers: [embyProvider, localProvider])

        #expect(DonbyMTVModule.isInstalled == true)
        #expect(DonbyMTVSourceRegistry.shared.provider(for: .emby) != nil)
        #expect(DonbyMTVSourceRegistry.shared.provider(for: .local) != nil)

        DonbyMTVModule.uninstall()
        #expect(DonbyMTVModule.isInstalled == false)
        #expect(DonbyMTVSourceRegistry.shared.allProviders().isEmpty)
    }

    // MARK: - 2. Catalog Aggregation, Dedup, Artist Grouping & Filtering

    @Test("Aggregation ON merges enabled sources, skips disabled/unavailable, and deduplicates by priority and metadata richness")
    func aggregationOnDedupAndExclusion() {
        let sources = [
            MTVSourceDescriptor(id: "uhd-1", kind: .uhd, displayName: "UHDNow"),
            MTVSourceDescriptor(id: "emby-1", kind: .emby, displayName: "Home Emby"),
            MTVSourceDescriptor(id: "subsonic-1", kind: .subsonic, displayName: "Navidrome"),
            MTVSourceDescriptor(id: "webdav-disabled", kind: .webdav, displayName: "Disabled WebDAV"),
            MTVSourceDescriptor(id: "m3u-offline", kind: .m3u, displayName: "Offline M3U", isAvailable: false)
        ]

        // Duplicate 1: Same sparse metadata -> higher-priority source (.uhd > .emby) wins.
        let dup1Emby = makeItem(
            id: "emby-tour-sparse",
            sourceId: "emby-1",
            sourceKind: .emby,
            title: "World Tour Live",
            artist: "Jay Chou",
            year: 2023
        )
        let dup1UHD = makeItem(
            id: "uhd-tour-sparse",
            sourceId: "uhd-1",
            sourceKind: .uhd,
            title: "World Tour Live",
            artist: "Jay Chou",
            year: 2023
        )

        // Duplicate 2: Lower-priority .emby has chapters + artwork + 4K badge vs bare .uhd -> richer .emby wins.
        let dup2UHDBare = makeItem(
            id: "uhd-encore-bare",
            sourceId: "uhd-1",
            sourceKind: .uhd,
            title: "Taipei Arena Encore",
            artist: "Mayday",
            year: 2024
        )
        let dup2EmbyRich = makeItem(
            id: "emby-encore-rich",
            sourceId: "emby-1",
            sourceKind: .emby,
            title: "Taipei Arena Encore",
            artist: "Mayday",
            year: 2024,
            artworkURL: "https://example.invalid/poster.jpg",
            qualityBadge: "4K HDR Remux",
            chapters: [
                MTVChapterTrack(index: 0, title: "Opening", startSeconds: 0, endSeconds: 240),
                MTVChapterTrack(index: 1, title: "Stubborn", startSeconds: 240, endSeconds: 520)
            ]
        )

        // Items from disabled and unavailable sources must be excluded.
        let disabledItem = makeItem(
            id: "webdav-hidden",
            sourceId: "webdav-disabled",
            sourceKind: .webdav,
            title: "Should Be Excluded",
            artist: "Hidden Artist"
        )
        let offlineItem = makeItem(
            id: "m3u-hidden",
            sourceId: "m3u-offline",
            sourceKind: .m3u,
            title: "Offline Stream",
            artist: "Offline Artist"
        )

        // Cross-server artist items for Jay Chou (concert on uhd-1, MV on emby-1, audio on subsonic-1)
        let jayMV = makeItem(
            id: "emby-jay-mv",
            sourceId: "emby-1",
            sourceKind: .emby,
            contentKind: .musicVideo,
            title: "Nocturne",
            artist: "jay chou",
            year: 2005,
            artworkURL: "https://example.invalid/jay-mv.jpg"
        )
        let jayAudio = makeItem(
            id: "subsonic-jay-audio",
            sourceId: "subsonic-1",
            sourceKind: .subsonic,
            contentKind: .audioTrack,
            title: "Sunny Day",
            artist: "Jay Chou",
            year: 2003,
            qualityBadge: "FLAC 24bit"
        )

        let result = MTVCatalogAggregator.aggregate(
            sources: sources,
            items: [dup1Emby, dup1UHD, dup2UHDBare, dup2EmbyRich, disabledItem, offlineItem, jayMV, jayAudio],
            aggregateServers: true,
            disabledSourceIds: ["webdav-disabled"]
        )

        #expect(result.mode == .aggregated)
        #expect(result.activeSources.map(\.id) == ["uhd-1", "emby-1", "subsonic-1"])

        let itemIds = Set(result.items.map(\.id))
        #expect(itemIds == Set(["uhd-tour-sparse", "emby-encore-rich", "emby-jay-mv", "subsonic-jay-audio"]))
        #expect(!itemIds.contains("emby-tour-sparse"))
        #expect(!itemIds.contains("uhd-encore-bare"))
        #expect(!itemIds.contains("webdav-hidden"))
        #expect(!itemIds.contains("m3u-hidden"))

        // Cross-server artist grouping: Jay Chou has 1 concert + 1 MV + 1 audio across 3 sources
        let jaySummary = result.artists.first { $0.normalizedName == MTVMediaItem.normalizeToken("Jay Chou") }
        #expect(jaySummary != nil)
        #expect(jaySummary?.itemCount == 3)
        #expect(jaySummary?.concertCount == 1)
        #expect(jaySummary?.musicVideoCount == 1)
        #expect(jaySummary?.audioTrackCount == 1)
        #expect(jaySummary?.sourceIds == ["uhd-1", "emby-1", "subsonic-1"])
        #expect(jaySummary?.avatarURL == "https://example.invalid/jay-mv.jpg")
    }

    @Test("Aggregation OFF strictly isolates to selectedSingleSourceId and falls back to first available")
    func aggregationOffSingleSourceIsolation() {
        let sources = [
            MTVSourceDescriptor(id: "uhd-1", kind: .uhd, displayName: "UHDNow"),
            MTVSourceDescriptor(id: "emby-1", kind: .emby, displayName: "Home Emby")
        ]
        let items = [
            makeItem(id: "u1", sourceId: "uhd-1", sourceKind: .uhd, title: "Concert A", artist: "Artist A"),
            makeItem(id: "e1", sourceId: "emby-1", sourceKind: .emby, title: "Concert B", artist: "Artist B"),
            makeItem(id: "e2", sourceId: "emby-1", sourceKind: .emby, contentKind: .musicVideo, title: "MV B", artist: "Artist B")
        ]

        // Explicit selection
        let embyOnly = MTVCatalogAggregator.aggregate(
            sources: sources,
            items: items,
            aggregateServers: false,
            selectedSingleSourceId: "emby-1"
        )
        #expect(embyOnly.mode == .singleSource(sourceId: "emby-1"))
        #expect(embyOnly.selectedSingleSourceId == "emby-1")
        #expect(embyOnly.activeSources.map(\.id) == ["emby-1"])
        #expect(embyOnly.items.map(\.id) == ["e1", "e2"])
        #expect(embyOnly.artists.count == 1)
        #expect(embyOnly.artists.first?.sourceIds == ["emby-1"])

        // Missing/invalid selection defaults to first available source ("uhd-1")
        let fallback = MTVCatalogAggregator.aggregate(
            sources: sources,
            items: items,
            aggregateServers: false,
            selectedSingleSourceId: "non-existent-server"
        )
        #expect(fallback.mode == .singleSource(sourceId: "uhd-1"))
        #expect(fallback.selectedSingleSourceId == "uhd-1")
        #expect(fallback.items.map(\.id) == ["u1"])
    }

    @Test("Filtering by content kind, artist normalized name, search query, and random roam exclusion")
    func filteringAndRandomRoam() {
        let items = [
            makeItem(
                id: "c1",
                sourceId: "s1",
                sourceKind: .uhd,
                contentKind: .concert,
                title: "Opus Live 2024",
                artist: "Jay Chou",
                chapters: [MTVChapterTrack(index: 0, title: "Rice Field", startSeconds: 0, endSeconds: 240)]
            ),
            makeItem(
                id: "mv1",
                sourceId: "s1",
                sourceKind: .emby,
                contentKind: .musicVideo,
                title: "Nocturne MV",
                artist: "Jay Chou"
            ),
            makeItem(
                id: "a1",
                sourceId: "s2",
                sourceKind: .subsonic,
                contentKind: .audioTrack,
                title: "First Love",
                artist: "Hikaru Utada",
                album: "First Love"
            )
        ]

        #expect(MTVCatalogAggregator.filterItems(items, contentKind: .concert).map(\.id) == ["c1"])
        #expect(MTVCatalogAggregator.filterItems(items, contentKind: .audioTrack).map(\.id) == ["a1"])
        #expect(
            MTVCatalogAggregator.filterItems(items, artistNormalizedName: "jaychou").map(\.id) == ["c1", "mv1"]
        )
        // Multi-token search hits chapter title as well
        #expect(
            MTVCatalogAggregator.filterItems(items, searchQuery: "jay rice").map(\.id) == ["c1"]
        )

        // Random roam never picks excluded ID when alternatives exist
        var rng = SeededRNG(seed: 42)
        for _ in 0..<25 {
            let picked = MTVCatalogAggregator.pickRandomItem(from: items, excludingId: "c1", using: &rng)
            #expect(picked != nil)
            #expect(picked?.id != "c1")
        }

        // Empty list returns nil; single-item list respects fallback flag
        #expect(MTVCatalogAggregator.pickRandomItem(from: [], excludingId: "c1", using: &rng) == nil)
        let singleOnly = [items[0]]
        #expect(MTVCatalogAggregator.pickRandomItem(from: singleOnly, excludingId: "c1", fallbackToExcluded: true, using: &rng)?.id == "c1")
        #expect(MTVCatalogAggregator.pickRandomItem(from: singleOnly, excludingId: "c1", fallbackToExcluded: false, using: &rng) == nil)
    }

    @Test("Async fetchCatalog forwards custom partitions and isolates per-source failures")
    func asyncFetchCatalogPartialFailureResilience() async {
        let previousProviders = DonbyMTVSourceRegistry.shared.allProviders()
        defer {
            DonbyMTVModule.uninstall()
            for p in previousProviders {
                DonbyMTVSourceRegistry.shared.register(p)
            }
        }
        DonbyMTVModule.uninstall()

        let captureBox = PartitionCaptureBox()
        let uhdSource = MTVSourceDescriptor(id: "uhd-main", kind: .uhd, displayName: "UHDNow")
        let embySource = MTVSourceDescriptor(id: "emby-broken", kind: .emby, displayName: "Broken Emby")

        let uhdItem = makeItem(id: "u-live", sourceId: "uhd-main", sourceKind: .uhd, title: "Live 4K", artist: "Eason Chan")

        struct MockFailure: LocalizedError {
            var errorDescription: String? { "Simulated timeout" }
        }

        let uhdProvider = MockMTVProvider(
            sourceKind: .uhd,
            sources: [uhdSource],
            itemsBySourceId: ["uhd-main": [uhdItem]],
            capturedPartitions: { sourceId, partitions in
                captureBox.record(sourceId: sourceId, partitions: partitions)
            }
        )
        let embyProvider = MockMTVProvider(
            sourceKind: .emby,
            sources: [embySource],
            errorBySourceId: ["emby-broken": MockFailure()]
        )
        DonbyMTVModule.install(providers: [uhdProvider, embyProvider])

        let settings = MTVModuleSettingsSnapshot(
            isEnabled: true,
            aggregateServers: true,
            uhdCustomPartitions: ["uhd-main": ["part-concert", "part-live"]]
        )

        let result = await MTVCatalogAggregator.fetchCatalog(
            host: MTVHostContextSnapshot(),
            settings: settings
        )

        #expect(result.items.map(\.id) == ["u-live"])
        #expect(result.sourceErrors["emby-broken"] == "Simulated timeout")
        #expect(result.sourceErrors["uhd-main"] == nil)
        #expect(captureBox.value(for: "uhd-main") == Set(["part-concert", "part-live"]))
    }

    // MARK: - 3. Setlist Engine: Parsing, Navigation, Loop & Chapter Slice

    @Test("MTVSetlistEngine parses Artist - Title and numbered chapters cleanly and infers endSeconds")
    func setlistParsingAndConversion() {
        let rawChapters = [
            PlaybackChapterItem(id: 1, startSeconds: 0, endSeconds: 0, title: "01. Opening Overture"),
            PlaybackChapterItem(id: 2, startSeconds: 180, endSeconds: 0, title: "02. Jay Chou - Nocturne"),
            PlaybackChapterItem(id: 3, startSeconds: 420, endSeconds: 0, title: "A-Lin - Give Me A Reason"),
            PlaybackChapterItem(id: 4, startSeconds: 700, endSeconds: 0, title: "04 - Encore Finale")
        ]

        let engine = MTVSetlistEngine(chapters: rawChapters, totalDurationSeconds: 1000)
        #expect(engine.tracks.count == 4)

        #expect(engine.tracks[0].title == "Opening Overture")
        #expect(engine.tracks[0].artist == nil)
        #expect(engine.tracks[0].startSeconds == 0)
        #expect(engine.tracks[0].endSeconds == 180)

        #expect(engine.tracks[1].title == "Nocturne")
        #expect(engine.tracks[1].artist == "Jay Chou")
        #expect(engine.tracks[1].startSeconds == 180)
        #expect(engine.tracks[1].endSeconds == 420)

        #expect(engine.tracks[2].title == "Give Me A Reason")
        #expect(engine.tracks[2].artist == "A-Lin")
        #expect(engine.tracks[2].startSeconds == 420)
        #expect(engine.tracks[2].endSeconds == 700)

        #expect(engine.tracks[3].title == "Encore Finale")
        #expect(engine.tracks[3].artist == nil)
        #expect(engine.tracks[3].startSeconds == 700)
        #expect(engine.tracks[3].endSeconds == 1000)
    }

    @Test("MTVSetlistEngine active track resolution, prev/next stepping, single-track loop, and slice bookmark")
    func setlistNavigationLoopAndSlice() {
        let chapters = [
            PlaybackChapterItem(id: 0, startSeconds: 0, endSeconds: 200, title: "01. Track One"),
            PlaybackChapterItem(id: 1, startSeconds: 200, endSeconds: 450, title: "02. Artist B - Track Two"),
            PlaybackChapterItem(id: 2, startSeconds: 450, endSeconds: 720, title: "03. Track Three")
        ]
        var engine = MTVSetlistEngine(chapters: chapters, totalDurationSeconds: 720)

        // Active track resolution by timestamp
        #expect(engine.updatePlaybackTime(12.0)?.index == 0)
        #expect(engine.updatePlaybackTime(200.0)?.index == 1)
        #expect(engine.activeTrackIndex == 1)

        // Previous & next track
        #expect(engine.previousTrack()?.index == 0)
        #expect(engine.nextTrack()?.index == 2)

        // Restart current track when past threshold if opted in
        #expect(engine.previousTrack(fromCurrentTime: 215.0, restartCurrentIfPastThreshold: true)?.index == 1)
        #expect(engine.previousTrack(fromCurrentTime: 201.5, restartCurrentIfPastThreshold: true)?.index == 0)

        // Stepping updates activeTrackIndex
        #expect(engine.stepToNextTrack()?.index == 2)
        #expect(engine.nextTrack() == nil)
        #expect(engine.stepToPreviousTrack()?.index == 1)

        // Single-track loop OFF -> never triggers
        #expect(engine.shouldLoopBackToTrackStart(currentTime: 449.8) == false)

        // Single-track loop ON -> triggers within loopLeadToleranceSeconds (0.35s) and catches slight overshoot
        engine.isSingleTrackLoopEnabled = true
        #expect(engine.shouldLoopBackToTrackStart(currentTime: 300.0) == false)
        #expect(engine.shouldLoopBackToTrackStart(currentTime: 449.0) == false)
        #expect(engine.shouldLoopBackToTrackStart(currentTime: 449.7) == true)
        #expect(engine.loopTargetSeconds(forCurrentTime: 449.7) == 200.0)

        // Slight timer overshoot past 450s keeps locked track and still loops back to 200s
        #expect(engine.updatePlaybackTime(450.4)?.index == 1)
        #expect(engine.shouldLoopBackToTrackStart(currentTime: 450.4) == true)
        #expect(engine.loopTargetSeconds(forCurrentTime: 450.4) == 200.0)

        // Bookmark chapter slice into MTVPlaylistSliceEntry
        let concert = makeItem(
            id: "concert-1",
            sourceId: "uhd-1",
            sourceKind: .uhd,
            title: "Arena Live",
            artist: "Main Artist",
            durationSeconds: 720
        )
        let slice = engine.makeSliceEntry(forTrackAt: 1, parentItem: concert)
        #expect(slice != nil)
        #expect(slice?.chapterIndex == 1)
        #expect(slice?.trackTitle == "Track Two")
        #expect(slice?.artist == "Artist B")
        #expect(slice?.startSeconds == 200)
        #expect(slice?.endSeconds == 450)
        #expect(slice?.durationSeconds == 250)
    }

    // MARK: - 4. Playlist Store & Playback Queue Persistence

    @Test("MTVPlaylistStore persists whole items, chapter slices, and queue state across reloads in isolated temp dir")
    func playlistStoreAndQueuePersistence() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MTVPlaylistStore(baseDirectoryURL: tempDir)
        #expect(store.storageFileURL.lastPathComponent == "mtv_playlists.v1.json")
        #expect(store.allPlaylists().isEmpty)

        let concert = makeItem(
            id: "concert-live",
            sourceId: "uhd-1",
            sourceKind: .uhd,
            contentKind: .concert,
            title: "Tokyo Dome Live",
            artist: "Perfume",
            durationSeconds: 5400,
            artworkURL: "https://example.invalid/dome.jpg"
        )
        let mv = makeItem(
            id: "mv-01",
            sourceId: "emby-1",
            sourceKind: .emby,
            contentKind: .musicVideo,
            title: "Polyrhythm",
            artist: "Perfume",
            durationSeconds: 255
        )
        let slice = MTVPlaylistSliceEntry(
            parentItem: concert,
            chapterIndex: 4,
            trackTitle: "Laser Beam",
            artist: "Perfume",
            startSeconds: 1200,
            endSeconds: 1460
        )

        let created = store.createPlaylist(name: "Late Night Live")
        store.addItem(mv, toPlaylist: created.id)
        store.addSlice(slice, toPlaylist: created.id)
        // Duplicate add is idempotent
        store.addSlice(slice, toPlaylist: created.id)
        store.renamePlaylist(id: created.id, newName: "Favorites Live")

        store.updateQueue { queue in
            queue.replaceQueue(with: [.item(mv), .chapterSlice(slice), .item(concert)], startAt: 0)
            queue.repeatMode = .repeatAll
            _ = queue.advance()
        }

        // Reload from disk using a fresh store instance
        let reloaded = MTVPlaylistStore(baseDirectoryURL: tempDir)
        let playlists = reloaded.allPlaylists()
        #expect(playlists.count == 1)
        #expect(playlists[0].name == "Favorites Live")
        #expect(playlists[0].itemCount == 2)
        #expect(playlists[0].wholeItems.map(\.id) == ["mv-01"])
        #expect(playlists[0].sliceEntries.count == 1)
        #expect(playlists[0].sliceEntries[0].startSeconds == 1200)
        #expect(playlists[0].sliceEntries[0].endSeconds == 1460)
        #expect(playlists[0].sliceEntries[0].trackTitle == "Laser Beam")

        let persistedQueue = reloaded.currentQueue()
        #expect(persistedQueue.count == 3)
        #expect(persistedQueue.currentIndex == 1)
        #expect(persistedQueue.currentEntry?.isChapterSlice == true)
        #expect(persistedQueue.currentEntry?.startSeconds == 1200)
        #expect(persistedQueue.repeatMode == .repeatAll)

        // Entry removal & playlist deletion persist
        reloaded.removeEntry(entryId: MTVPlaylistEntry.item(mv).id, fromPlaylist: created.id)
        #expect(reloaded.playlist(id: created.id)?.itemCount == 1)
        reloaded.deletePlaylist(id: created.id)
        #expect(MTVPlaylistStore(baseDirectoryURL: tempDir).allPlaylists().isEmpty)
    }

    @Test("MTVPlaybackQueue handles enqueueNext, move, remove, repeat modes, and deterministic shuffle navigation")
    func playbackQueueOperationsAndShuffle() {
        let items = (1...4).map { idx in
            makeItem(id: "t\(idx)", sourceId: "s1", sourceKind: .emby, title: "Song \(idx)", artist: "Artist")
        }

        var queue = MTVPlaybackQueue()
        queue.replaceQueue(with: [items[0], items[1], items[2]], startAt: 0)
        #expect(queue.currentEntry?.mediaItem.id == "t1")
        #expect(queue.upNextEntries.map(\.mediaItem.id) == ["t2", "t3"])

        // enqueueNext places item immediately after current
        queue.enqueueNext(items[3])
        #expect(queue.entries.map(\.mediaItem.id) == ["t1", "t4", "t2", "t3"])
        #expect(queue.advance()?.mediaItem.id == "t4")
        #expect(queue.previous()?.mediaItem.id == "t1")

        // repeatOne loops on auto advance, advances on manualSkip
        queue.repeatMode = .repeatOne
        #expect(queue.advance(manualSkip: false)?.mediaItem.id == "t1")
        #expect(queue.advance(manualSkip: true)?.mediaItem.id == "t4")

        // repeatAll wraps both forward and backward
        queue.repeatMode = .repeatAll
        _ = queue.jump(to: 3)
        #expect(queue.advance()?.mediaItem.id == "t1")
        #expect(queue.previous()?.mediaItem.id == "t3")

        // repeatOff stops at boundaries
        queue.repeatMode = .off
        _ = queue.jump(to: 3)
        #expect(queue.advance() == nil)
        _ = queue.jump(to: 0)
        #expect(queue.previous() == nil)

        // move keeps currentIndex pointing to active entry
        _ = queue.jump(to: 1) // t4
        queue.move(from: 1, to: 3)
        #expect(queue.currentIndex == 3)
        #expect(queue.currentEntry?.mediaItem.id == "t4")

        // remove adjusts currentIndex cleanly
        queue.remove(at: 0)
        #expect(queue.currentIndex == 2)
        #expect(queue.currentEntry?.mediaItem.id == "t4")

        // Shuffle anchors current entry first and supports reversible advance/previous
        var rng = SeededRNG(seed: 99)
        queue.setShuffleEnabled(true, using: &rng)
        #expect(queue.isShuffleEnabled == true)
        #expect(queue.shuffleOrder.count == queue.count)
        #expect(queue.shuffleOrder.first == queue.currentIndex)

        let startId = queue.currentEntry?.mediaItem.id
        let nextShuffled = queue.advance()?.mediaItem.id
        #expect(nextShuffled != nil)
        #expect(nextShuffled != startId)
        #expect(queue.previous()?.mediaItem.id == startId)
    }

    @Test("MTVPlaylistStore default path honors DonbyStoragePaths.applicationSupportDirectoryURL and handles corrupt JSON")
    func playlistStoreDefaultPathAndCorruptRecovery() throws {
        let defaultDir = MTVPlaylistStore.defaultStorageDirectoryURL
        let expectedDir = DonbyStoragePaths.applicationSupportDirectoryURL.appendingPathComponent("Donby", isDirectory: true)
        #expect(defaultDir.standardizedFileURL == expectedDir.standardizedFileURL)

        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let corruptURL = tempDir.appendingPathComponent(MTVPlaylistStore.fileName)
        try Data("{ invalid json".utf8).write(to: corruptURL)

        let store = MTVPlaylistStore(baseDirectoryURL: tempDir)
        #expect(store.allPlaylists().isEmpty)
        #expect(store.currentQueue().isEmpty)
    }
}
#endif
