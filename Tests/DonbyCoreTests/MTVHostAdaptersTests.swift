#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyMTVModule

private final class MockUHDBridge: DonbyMTVUHDHostBridge, @unchecked Sendable {
    let partitions: [MTVLibraryPartitionOption]
    let itemsByPartition: [String: [MTVMediaItem]]
    private(set) var lastRequestedPartitionIds: Set<String> = []

    init(
        partitions: [MTVLibraryPartitionOption],
        itemsByPartition: [String: [MTVMediaItem]]
    ) {
        self.partitions = partitions
        self.itemsByPartition = itemsByPartition
    }

    func fetchPartitions(server: EmbyServerConfig) async -> [MTVLibraryPartitionOption] {
        partitions
    }

    func fetchItems(
        server: EmbyServerConfig,
        partitionIds: Set<String>
    ) async throws -> [MTVMediaItem] {
        lastRequestedPartitionIds = partitionIds
        return partitionIds.sorted().flatMap { itemsByPartition[$0] ?? [] }
    }

    func resolvePlayback(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async throws -> ResolvedPlaybackResource? {
        guard let url = URL(string: "https://cdn.example.com/\(item.id).mkv") else { return nil }
        return ResolvedPlaybackResource(
            streamURL: url,
            headers: [:],
            playSessionId: "mock-uhd-session",
            mediaSource: MediaSourceInfo(id: item.id, name: item.title, sourceProtocol: "Http", isRemote: true),
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "mock-uhd"
        )
    }
}

@Suite(.serialized)
struct MTVHostAdaptersTests {
    @Test func uhdAdapterGracefulFallbackWhenBridgeAbsent() async {
        DonbyMTVSourceRegistry.shared.registerUHDBridge(nil)
        let server = EmbyServerConfig(
            name: "UHD Test",
            type: .uhdNative,
            host: "uhd.example.com",
            username: "tester",
            accessToken: "token-1"
        )
        let host = MTVHostContextSnapshot(servers: [server])
        let adapter = UHDMTVSourceAdapter()

        let sources = await adapter.discoverSources(host: host)
        #expect(sources.isEmpty)

        let fakeSource = MTVSourceDescriptor(
            id: UHDMTVSourceAdapter.makeSourceId(for: server.id),
            kind: .uhd,
            displayName: server.name,
            serverId: server.id
        )
        let partitions = await adapter.fetchPartitions(for: fakeSource, host: host)
        #expect(partitions.isEmpty)
        let items = try? await adapter.fetchItems(for: fakeSource, selectedPartitionIds: nil, host: host)
        #expect(items?.isEmpty == true)
    }

    @Test func uhdAdapterAutoMatchesAndRespectsCustomPartitions() async throws {
        let server = EmbyServerConfig(
            name: "UHD Main",
            type: .uhdNative,
            host: "uhd.example.com",
            username: "tester",
            accessToken: "token-2"
        )
        let sourceId = UHDMTVSourceAdapter.makeSourceId(for: server.id)
        let concertPart = MTVLibraryPartitionOption(
            id: "col-concert",
            sourceId: sourceId,
            title: "演唱会",
            isAutoMatchedConcert: true
        )
        let moviePart = MTVLibraryPartitionOption(
            id: "col-movie",
            sourceId: sourceId,
            title: "电影",
            isAutoMatchedConcert: false
        )
        let concertItem = MTVMediaItem(
            id: "\(sourceId):1",
            sourceId: sourceId,
            sourceKind: .uhd,
            sourceName: server.name,
            contentKind: .concert,
            title: "Live in Tokyo",
            artist: "Sample Band"
        )
        let movieItem = MTVMediaItem(
            id: "\(sourceId):2",
            sourceId: sourceId,
            sourceKind: .uhd,
            sourceName: server.name,
            contentKind: .concert,
            title: "Custom Selection",
            artist: "Other Band"
        )
        let mockBridge = MockUHDBridge(
            partitions: [concertPart, moviePart],
            itemsByPartition: [
                "col-concert": [concertItem],
                "col-movie": [movieItem]
            ]
        )

        DonbyMTVSourceRegistry.shared.registerUHDBridge(mockBridge)
        defer { DonbyMTVSourceRegistry.shared.registerUHDBridge(nil) }

        let host = MTVHostContextSnapshot(servers: [server])
        let adapter = UHDMTVSourceAdapter()

        let sources = await adapter.discoverSources(host: host)
        #expect(sources.count == 1)
        let source = sources[0]

        let autoItems = try await adapter.fetchItems(for: source, selectedPartitionIds: nil, host: host)
        #expect(mockBridge.lastRequestedPartitionIds == Set(["col-concert"]))
        #expect(autoItems.map(\.id) == [concertItem.id])

        let customItems = try await adapter.fetchItems(for: source, selectedPartitionIds: Set(["col-movie"]), host: host)
        #expect(mockBridge.lastRequestedPartitionIds == Set(["col-movie"]))
        #expect(customItems.map(\.id) == [movieItem.id])

        let resolved = try await adapter.resolvePlayback(for: concertItem, host: host)
        #expect(resolved?.streamURL.absoluteString == "https://cdn.example.com/\(concertItem.id).mkv")
    }

    @Test func embyAdapterAutoClassifiesLibrariesAndItems() async {
        #expect(EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "musicvideos", name: "Videos"))
        #expect(EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "music", name: "Library"))
        #expect(EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "movies", name: "演唱会合集"))
        #expect(EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "movies", name: "Live Concerts"))
        #expect(!EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "movies", name: "Sci-Fi Movies"))
        #expect(!EmbyMTVSourceAdapter.isAutoMatchedConcertLibrary(collectionType: "tvshows", name: "Drama"))

        #expect(
            EmbyMTVSourceAdapter.classifyContentKind(
                itemType: "Audio",
                collectionType: "music",
                libraryName: "Music",
                itemTitle: "Track 1",
                durationSeconds: 210
            ) == .audioTrack
        )
        #expect(
            EmbyMTVSourceAdapter.classifyContentKind(
                itemType: "MusicVideo",
                collectionType: "musicvideos",
                libraryName: "MV",
                itemTitle: "Artist - Single",
                durationSeconds: 240
            ) == .musicVideo
        )
        #expect(
            EmbyMTVSourceAdapter.classifyContentKind(
                itemType: "Movie",
                collectionType: "movies",
                libraryName: "演唱会",
                itemTitle: "World Tour 2025",
                durationSeconds: 7200
            ) == .concert
        )

        let uhdServer = EmbyServerConfig(name: "UHD", type: .uhdNative, host: "uhd.example.com", username: "u", accessToken: "t")
        let embyServer = EmbyServerConfig(name: "NAS Emby", type: .emby, host: "emby.local", username: "u", accessToken: "t")
        let adapter = EmbyMTVSourceAdapter()
        let sources = await adapter.discoverSources(host: MTVHostContextSnapshot(servers: [uhdServer, embyServer]))
        #expect(sources.count == 1)
        #expect(sources[0].serverId == embyServer.id)
    }

    @Test func localAdapterScansSupportedMediaAndOfflineSnapshots() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("donby-mtv-local-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let mkvURL = tempDir.appendingPathComponent("Artist A - Concert Live.mkv")
        let flacURL = tempDir.appendingPathComponent("Artist B - Acoustic Track.flac")
        let isoURL = tempDir.appendingPathComponent("Artist C - World Tour.iso")
        let strmURL = tempDir.appendingPathComponent("Artist D - Streamed MV.strm")
        let ignoredURL = tempDir.appendingPathComponent("notes.txt")

        try Data("mkv".utf8).write(to: mkvURL)
        try Data("flac".utf8).write(to: flacURL)
        try Data("iso".utf8).write(to: isoURL)
        try Data("https://stream.example.com/mv.mp4|User-Agent=DonbyTest\n".utf8).write(to: strmURL)
        try Data("ignore me".utf8).write(to: ignoredURL)

        let offline = MTVOfflineDownloadSnapshot(
            itemId: "off-1",
            title: "Offline Live Show",
            seriesName: "Artist E",
            localPath: tempDir.appendingPathComponent("offline_show.mp4").path,
            durationSeconds: 3600
        )
        let host = MTVHostContextSnapshot(
            localFolders: [LocalMediaFolder(name: "Concerts", path: tempDir.path)],
            offlineDownloads: [offline]
        )

        let adapter = LocalMTVSourceAdapter()
        let sources = await adapter.discoverSources(host: host)
        #expect(sources.count == 1)
        let source = sources[0]

        let partitions = await adapter.fetchPartitions(for: source, host: host)
        #expect(partitions.count == 2)

        let items = try await adapter.fetchItems(for: source, selectedPartitionIds: nil, host: host)
        #expect(items.count == 5)

        let mkvItem = try #require(items.first { $0.title == "Concert Live" })
        #expect(mkvItem.artist == "Artist A")
        #expect(mkvItem.contentKind == .concert)
        #expect(mkvItem.playbackHint.localPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == mkvURL.resolvingSymlinksInPath().path)

        let flacItem = try #require(items.first { $0.title == "Acoustic Track" })
        #expect(flacItem.contentKind == .audioTrack)
        #expect(flacItem.playbackHint.isAudioOnly)

        let isoItem = try #require(items.first { $0.title == "World Tour" })
        #expect(isoItem.contentKind == .concert)
        #expect(isoItem.playbackHint.isBlurayISO)

        let strmItem = try #require(items.first { $0.title == "Streamed MV" })
        #expect(strmItem.playbackHint.streamURLString == "https://stream.example.com/mv.mp4")
        #expect(strmItem.playbackHint.headers["User-Agent"] == "DonbyTest")

        let offlineItem = try #require(items.first { $0.title == "Offline Live Show" })
        #expect(offlineItem.artist == "Artist E")

        let resolvedLocal = try await adapter.resolvePlayback(for: mkvItem, host: host)
        #expect(resolvedLocal?.streamURL.isFileURL == true)
        #expect(resolvedLocal?.localOriginFileURL?.resolvingSymlinksInPath().path == mkvURL.resolvingSymlinksInPath().path)

        let resolvedStrm = try await adapter.resolvePlayback(for: strmItem, host: host)
        #expect(resolvedStrm?.streamURL.absoluteString == "https://stream.example.com/mv.mp4")
        #expect(resolvedStrm?.headers["User-Agent"] == "DonbyTest")
    }
}
#endif
