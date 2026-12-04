import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

// MARK: - Deterministic Offline URLProtocol Mock

private final class MockTMDBRouter: @unchecked Sendable {
    static let shared = MockTMDBRouter()
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private let lock = NSLock()
    private var handlersByHost: [String: Handler] = [:]
    private var requestCountsByHost: [String: Int] = [:]

    func register(host: String, handler: @escaping Handler) {
        lock.lock()
        handlersByHost[host] = handler
        requestCountsByHost[host] = 0
        lock.unlock()
    }

    func unregister(host: String) {
        lock.lock()
        handlersByHost.removeValue(forKey: host)
        requestCountsByHost.removeValue(forKey: host)
        lock.unlock()
    }

    func requestCount(for host: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requestCountsByHost[host] ?? 0
    }

    func resetCounts(for host: String) {
        lock.lock()
        requestCountsByHost[host] = 0
        lock.unlock()
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        guard let host = request.url?.host else { throw URLError(.badURL) }
        lock.lock()
        let handler = handlersByHost[host]
        requestCountsByHost[host, default: 0] += 1
        lock.unlock()
        guard let handler else { throw URLError(.cannotFindHost) }
        return try handler(request)
    }
}

private final class MockTMDBURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (response, data) = try MockTMDBRouter.shared.handle(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Test Suite

@Suite("Series & Collections Tests", .serialized)
struct SeriesCollectionTests {
    private static func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockTMDBURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func makeTempCacheFile() throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-series-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("tmdb_collections_v1.json"))
    }

    private static func makeJSONResponse(url: URL, statusCode: Int = 200, json: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: url, statusCode: statusCode, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(json.utf8))
    }

    private static func makeMovieItem(
        id: String, name: String, originalTitle: String? = nil, year: Int? = nil,
        premiereDate: String? = nil, tmdbId: String? = nil, played: Bool? = nil, overview: String? = nil
    ) -> EmbyItem {
        EmbyItem(
            id: id, name: name, originalTitle: originalTitle, type: "Movie", overview: overview,
            productionYear: year, premiereDate: premiereDate,
            userData: played.map { EmbyUserData(played: $0) },
            providerIds: tmdbId.map { ["Tmdb": $0] }
        )
    }

    // MARK: 1. EmbyItem Series/Collection Helpers

    @Test func embyItemBoxSetAndLibraryHelpers() {
        #expect(EmbyItem(id: "bs-1", name: "LOTR", type: "BoxSet").isBoxSet)
        #expect(EmbyItem(id: "bs-2", name: "Matrix", type: "boxset").isBoxSet)
        #expect(!EmbyItem(id: "m-1", name: "Inception", type: "Movie").isBoxSet)
        #expect(!EmbyItem(id: "u-1", name: "Unknown", type: nil).isBoxSet)

        #expect(EmbyItem(id: "l-1", name: "Collections", type: "CollectionFolder", collectionType: "boxsets").isBoxSetLibrary)
        #expect(EmbyItem(id: "l-2", name: "Collections", type: "CollectionFolder", collectionType: "BoxSets").isBoxSetLibrary)
        #expect(!EmbyItem(id: "l-3", name: "Movies", type: "CollectionFolder", collectionType: "movies").isBoxSetLibrary)
        #expect(!EmbyItem(id: "l-4", name: "Other", type: "CollectionFolder", collectionType: nil).isBoxSetLibrary)
    }

    @Test func embyItemTmdbIdParsingAndOverviewFallback() {
        let exact = EmbyItem(id: "1", name: "A", providerIds: ["Tmdb": "120"])
        let lowerWhitespace = EmbyItem(id: "2", name: "B", providerIds: ["tmdb": "  121 \n "])
        let nonNumeric = EmbyItem(id: "3", name: "C", providerIds: ["TMDB": "tt0120737"])
        let blankValue = EmbyItem(id: "4", name: "D", providerIds: ["tmdb": "   "])
        let noProviders = EmbyItem(id: "5", name: "E", providerIds: nil)

        #expect(exact.tmdbIdValue == "120" && exact.tmdbIntId == 120)
        #expect(lowerWhitespace.tmdbIdValue == "121" && lowerWhitespace.tmdbIntId == 121)
        #expect(nonNumeric.tmdbIdValue == "tt0120737" && nonNumeric.tmdbIntId == nil)
        #expect(blankValue.tmdbIdValue == nil && blankValue.tmdbIntId == nil)
        #expect(noProviders.tmdbIdValue == nil && noProviders.tmdbIntId == nil)

        let existingOverview = EmbyItem(id: "o-1", name: "Has Overview", overview: "Original overview.")
        #expect(existingOverview.withOverviewFallback("Fallback overview.").overview == "Original overview.")

        let emptyOverview = EmbyItem(id: "o-2", name: "Empty", overview: "   ")
        #expect(emptyOverview.withOverviewFallback("  Trimmed fallback.  ").overview == "Trimmed fallback.")

        let nilOverview = EmbyItem(id: "o-3", name: "Nil", overview: nil)
        #expect(nilOverview.withOverviewFallback("   ").overview == nil)
        #expect(nilOverview.withOverviewFallback(nil).overview == nil)
    }

    // MARK: 2. SeriesCollectionMatcher Pure Logic

    @Test func sortPartsChronologicallyHandlesDatesYearsMissingAndTieBreak() {
        let parts = [
            SeriesCollectionPart(id: "u-b", title: "Zeta", releaseDate: "   ", releaseYear: nil),
            SeriesCollectionPart(id: "p-2003", title: "Return", releaseDate: "2003-12-17", releaseYear: 2003),
            SeriesCollectionPart(id: "p-2001-yr", title: "Bonus", releaseDate: nil, releaseYear: 2001),
            SeriesCollectionPart(id: "p-2002-b", title: "Two Towers B", releaseDate: "2002-12-18", releaseYear: 2002),
            SeriesCollectionPart(id: "u-a", title: "Alpha", releaseDate: nil, releaseYear: nil),
            SeriesCollectionPart(id: "p-2001-full", title: "Fellowship", releaseDate: "2001-12-19", releaseYear: 2001),
            SeriesCollectionPart(id: "p-2002-a", title: "Two Towers A", releaseDate: "2002-12-18", releaseYear: 2002),
            SeriesCollectionPart(id: "p-1999-yr", title: "Prequel", releaseDate: nil, releaseYear: 1999)
        ]

        let sorted = SeriesCollectionMatcher.sortPartsChronologically(parts)
        #expect(sorted.map(\.id) == [
            "p-1999-yr", "p-2001-full", "p-2001-yr", "p-2002-a", "p-2002-b", "p-2003", "u-a", "u-b"
        ])
    }

    @Test func matchPartExactTmdbBeatsTitleAndPrioritizesPrimaryServer() {
        let serverPrimary = UUID()
        let serverSecondary = UUID()
        let serverTertiary = UUID()

        let tmdbPart = TMDBCollectionPartSnapshot(
            id: 120,
            title: "The Fellowship of the Ring",
            originalTitle: "The Lord of the Rings: The Fellowship of the Ring",
            releaseDate: "2001-12-19"
        )

        let titleOnlyHit = Self.makeMovieItem(id: "s1-title", name: "The Fellowship of the Ring", year: 2001)
        let exactTmdbHit = Self.makeMovieItem(id: "s1-exact", name: "LOTR I (Custom Title)", year: 2001, tmdbId: "120")
        let secondaryFallbackHit = Self.makeMovieItem(id: "s2-fallback", name: "the fellowship of the ring!", year: 2002)
        let tertiaryExactHit = Self.makeMovieItem(id: "s3-exact", name: "LOTR 1", year: 2001, tmdbId: "120")

        let result = SeriesCollectionMatcher.matchPart(
            tmdbPart: tmdbPart,
            candidatesByServer: [
                serverSecondary: (serverName: "Alpha Secondary", items: [secondaryFallbackHit]),
                serverPrimary: (serverName: "Zeta Primary", items: [titleOnlyHit, exactTmdbHit]),
                serverTertiary: (serverName: "Beta Tertiary", items: [tertiaryExactHit])
            ],
            primaryServerId: serverPrimary
        )

        #expect(result.primary?.serverId == serverPrimary)
        #expect(result.primary?.item.id == "s1-exact")
        #expect(result.alternates.map(\.serverId) == [serverTertiary, serverSecondary])
        #expect(Set(result.alternates.map(\.serverId)).count == 2)
        #expect(!result.alternates.contains(where: { $0.serverId == serverPrimary }))
    }

    @Test func matchPartRejectsYearMismatchAndConflictingTmdbId() {
        let serverId = UUID()
        let tmdbPart = TMDBCollectionPartSnapshot(id: 550, title: "Dune", originalTitle: "Dune", releaseDate: "2021-09-15")

        let wrongYear = Self.makeMovieItem(id: "m-1984", name: "Dune", year: 1984)
        let twoYearsOff = Self.makeMovieItem(id: "m-2023", name: "Dune", year: 2023)
        let conflictingTmdb = Self.makeMovieItem(id: "m-conflict", name: "Dune", year: 2021, tmdbId: "99999")

        let noMatch = SeriesCollectionMatcher.matchPart(
            tmdbPart: tmdbPart,
            candidatesByServer: [serverId: (serverName: "Main", items: [wrongYear, twoYearsOff, conflictingTmdb])],
            primaryServerId: serverId
        )
        #expect(noMatch.primary == nil)
        #expect(noMatch.alternates.isEmpty)

        let withinOneYear = Self.makeMovieItem(id: "m-2020", name: "Dune", year: 2020)
        let matched = SeriesCollectionMatcher.matchPart(
            tmdbPart: tmdbPart,
            candidatesByServer: [serverId: (serverName: "Main", items: [wrongYear, withinOneYear])],
            primaryServerId: serverId
        )
        #expect(matched.primary?.item.id == "m-2020")
    }

    @Test func mergeCollectionSupportsHybridPureBoxSetAndPureTmdb() {
        let srvA = EmbyServerConfig(name: "Home Emby", type: .emby, host: "a.local", username: "u", accessToken: "t", userId: "1")
        let srvB = EmbyServerConfig(name: "Remote Jellyfin", type: .jellyfin, host: "b.local", username: "u", accessToken: "t", userId: "2")

        let tmdbSnapshot = TMDBCollectionSnapshot(
            id: 119, name: "The Lord of the Rings Collection", originalName: "The Lord of the Rings Collection",
            overview: "TMDB overview", posterPath: "/lotr-poster.jpg", backdropPath: "/lotr-bg.jpg",
            parts: [
                TMDBCollectionPartSnapshot(id: 121, title: "The Two Towers", releaseDate: "2002-12-18", posterPath: "/p2.jpg"),
                TMDBCollectionPartSnapshot(id: 120, title: "The Fellowship of the Ring", releaseDate: "2001-12-19", posterPath: "/p1.jpg"),
                TMDBCollectionPartSnapshot(id: 122, title: "The Return of the King", releaseDate: "2003-12-17", posterPath: "/p3.jpg")
            ]
        )

        let boxSet = EmbyItem(id: "bs-lotr", name: "LOTR BoxSet", type: "BoxSet", overview: "Emby BoxSet overview")
        let child1 = Self.makeMovieItem(id: "e-1", name: "Fellowship", year: 2001, premiereDate: "2001-12-19", tmdbId: "120", played: true)
        let childExtra = Self.makeMovieItem(id: "e-extra", name: "LOTR Documentary", year: 2004, premiereDate: "2004-06-01", tmdbId: "9991")
        let remoteChild1 = Self.makeMovieItem(id: "r-1", name: "Fellowship 4K", year: 2001, tmdbId: "120")
        let remoteChild2 = Self.makeMovieItem(id: "r-2", name: "Two Towers 4K", year: 2002, tmdbId: "121")

        let crossMatches: [Int: [SeriesCollectionServerMatch]] = [
            120: [SeriesCollectionServerMatch(serverId: srvB.id, serverName: srvB.cardDisplayTitle, item: remoteChild1)],
            121: [SeriesCollectionServerMatch(serverId: srvB.id, serverName: srvB.cardDisplayTitle, item: remoteChild2)]
        ]

        // 1. Hybrid A+B merge
        let hybrid = SeriesCollectionMatcher.mergeCollection(
            tmdb: tmdbSnapshot, embyBoxSet: boxSet, embyBoxSetChildren: [child1, childExtra],
            embyServer: srvA, crossServerMatchesByTmdbId: crossMatches, primaryServerId: srvA.id
        )
        #expect(hybrid.source == .hybrid)
        #expect(hybrid.id == "tmdb:119")
        #expect(hybrid.overview == "Emby BoxSet overview")
        #expect(hybrid.parts.map(\.id) == ["tmdb:120", "tmdb:121", "tmdb:122", "emby:\(srvA.id.uuidString):e-extra"])
        #expect(hybrid.parts[0].matchedItem?.id == "e-1")
        #expect(hybrid.parts[0].matchedServerId == srvA.id)
        #expect(hybrid.parts[0].alternateMatches.map(\.item.id) == ["r-1"])
        #expect(hybrid.parts[1].matchedItem?.id == "r-2")
        #expect(hybrid.parts[1].matchedServerId == srvB.id)
        #expect(!hybrid.parts[2].isAvailable)
        #expect(hybrid.parts[3].matchedItem?.id == "e-extra")

        // 2. Pure Emby BoxSet
        let pureBoxSet = SeriesCollectionMatcher.mergeCollection(
            tmdb: nil, embyBoxSet: boxSet, embyBoxSetChildren: [childExtra, child1],
            embyServer: srvA, crossServerMatchesByTmdbId: [:], primaryServerId: srvA.id
        )
        #expect(pureBoxSet.source == .embyBoxSet)
        #expect(pureBoxSet.id == "boxset:\(srvA.id.uuidString):bs-lotr")
        #expect(pureBoxSet.parts.map(\.matchedItem?.id) == ["e-1", "e-extra"])

        // 3. Pure TMDB Collection
        let pureTmdb = SeriesCollectionMatcher.mergeCollection(
            tmdb: tmdbSnapshot, embyBoxSet: nil, embyBoxSetChildren: [],
            embyServer: nil, crossServerMatchesByTmdbId: crossMatches, primaryServerId: srvB.id
        )
        #expect(pureTmdb.source == .tmdbCollection)
        #expect(pureTmdb.id == "tmdb:119")
        #expect(pureTmdb.overview == "TMDB overview")
        #expect(pureTmdb.totalCount == 3 && pureTmdb.availableCount == 2)
    }

    // MARK: 3. SeriesCollectionInfo Computed Metrics

    @Test func seriesCollectionInfoMetricsNextPlayableAndSyntheticBoxSet() {
        let srvId = UUID()
        let partPlayed = SeriesCollectionPart(id: "p1", title: "Part 1", matchedItem: Self.makeMovieItem(id: "m-1", name: "Part 1", played: true), matchedServerId: srvId)
        let partUnavailable = SeriesCollectionPart(id: "p2", title: "Part 2", matchedItem: nil)
        let partUnwatched = SeriesCollectionPart(id: "p3", title: "Part 3", matchedItem: Self.makeMovieItem(id: "m-2", name: "Part 2", played: false), matchedServerId: srvId)

        let mixed = SeriesCollectionInfo(
            id: "tmdb:100", source: .tmdbCollection, name: "Trilogy", originalName: "Trilogy Orig",
            overview: "Epic trilogy.", tmdbCollectionId: 100, primaryServerId: srvId,
            posterURL: "https://image.tmdb.org/t/p/w500/poster.jpg",
            backdropURL: "https://image.tmdb.org/t/p/w1280/bg.jpg",
            parts: [partPlayed, partUnavailable, partUnwatched]
        )

        #expect(mixed.totalCount == 3)
        #expect(mixed.availableCount == 2)
        #expect(mixed.playedCount == 1)
        #expect(abs(mixed.progressFraction - (1.0 / 3.0)) < 0.0001)
        #expect(mixed.nextPlayablePart?.id == "p3")

        let allWatched = SeriesCollectionInfo(id: "tmdb:101", source: .tmdbCollection, name: "Watched", parts: [partUnavailable, partPlayed])
        #expect(allWatched.nextPlayablePart?.id == "p1")

        let noneAvailable = SeriesCollectionInfo(id: "tmdb:102", source: .tmdbCollection, name: "None", parts: [partUnavailable])
        #expect(noneAvailable.availableCount == 0 && noneAvailable.nextPlayablePart == nil)

        let empty = SeriesCollectionInfo(id: "tmdb:103", source: .tmdbCollection, name: "Empty", parts: [])
        #expect(empty.progressFraction == 0)

        let synthetic = mixed.makeSyntheticBoxSetItem()
        #expect(synthetic.isBoxSet)
        #expect(synthetic.id == "tmdb:100")
        #expect(synthetic.name == "Trilogy")
        #expect(synthetic.originalTitle == "Trilogy Orig")
        #expect(synthetic.serverId == srvId.uuidString)
        #expect(synthetic.uhdPosterURL == "https://image.tmdb.org/t/p/w500/poster.jpg")
        #expect(synthetic.uhdBackdropURL == "https://image.tmdb.org/t/p/w1280/bg.jpg")

        #expect(SeriesCollectionInfo.cleanedCollectionName("指环王（系列）") == "指环王")
        #expect(SeriesCollectionInfo.cleanedCollectionName("指环王 (系列)") == "指环王")
        #expect(SeriesCollectionInfo.cleanedCollectionName("指环王(系列)") == "指环王")
        #expect(SeriesCollectionInfo.cleanedCollectionName("指环王 （系列） ") == "指环王")
        #expect(SeriesCollectionInfo.cleanedCollectionName("The Lord of the Rings Collection") == "The Lord of the Rings Collection")
        #expect(SeriesCollectionInfo.cleanedCollectionName("（系列）") == "（系列）")
        #expect(SeriesCollectionInfo.cleanedCollectionName("   ") == "")
        let cnCollection = SeriesCollectionInfo(id: "tmdb:119", source: .tmdbCollection, name: "指环王（系列）", parts: [])
        #expect(cnCollection.displayName == "指环王")
    }

    // MARK: 4. TMDBPublicConfig

    @Test func tmdbPublicConfigKeyAndImageURLNormalization() {
        #expect(!TMDBPublicConfig.defaultAPIKey.isEmpty)
        #expect(!TMDBPublicConfig.apiKey.isEmpty)

        #expect(TMDBPublicConfig.posterURL(path: "/abc.jpg") == "https://image.tmdb.org/t/p/w500/abc.jpg")
        #expect(TMDBPublicConfig.posterURL(path: "abc.jpg") == "https://image.tmdb.org/t/p/w500/abc.jpg")
        #expect(TMDBPublicConfig.posterURL(path: "abc.jpg", size: "w342") == "https://image.tmdb.org/t/p/w342/abc.jpg")
        #expect(TMDBPublicConfig.backdropURL(path: "/bg.jpg") == "https://image.tmdb.org/t/p/w1280/bg.jpg")
        #expect(TMDBPublicConfig.backdropURL(path: "bg.jpg") == "https://image.tmdb.org/t/p/w1280/bg.jpg")
        #expect(TMDBPublicConfig.posterURL(path: "https://cdn.example.com/p.jpg") == "https://cdn.example.com/p.jpg")

        #expect(TMDBPublicConfig.posterURL(path: nil) == nil)
        #expect(TMDBPublicConfig.posterURL(path: "") == nil)
        #expect(TMDBPublicConfig.posterURL(path: "   ") == nil)
        #expect(TMDBPublicConfig.backdropURL(path: nil) == nil)
        #expect(TMDBPublicConfig.backdropURL(path: " \n ") == nil)
    }

    // MARK: 5. TMDBCollectionService Offline Mock URLProtocol Tests

    @Test func tmdbServiceResolvesCollectionWithEnglishOverviewFallbackAndPersistsCache() async throws {
        let host = "tmdb-fallback-\(UUID().uuidString.lowercased()).mock"
        let (tempDir, cacheFile) = try Self.makeTempCacheFile()
        defer {
            MockTMDBRouter.shared.unregister(host: host)
            try? FileManager.default.removeItem(at: tempDir)
        }

        MockTMDBRouter.shared.register(host: host) { request in
            let url = request.url!
            let lang = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "language" })?.value ?? ""

            if url.path == "/3/movie/120" {
                return Self.makeJSONResponse(url: url, json: #"{"id":120,"belongs_to_collection":{"id":119,"name":"指环王系列"}}"#)
            }
            if url.path == "/3/collection/119", lang == "zh-CN" {
                return Self.makeJSONResponse(url: url, json: #"{"id":119,"name":"指环王（系列）","original_name":"The Lord of the Rings Collection","overview":"   ","poster_path":"/lotr-zh.jpg","backdrop_path":"/lotr-bg.jpg","parts":[{"id":120,"title":"指环王：护戒使者","original_title":"The Fellowship of the Ring","release_date":"2001-12-19","poster_path":"/p1.jpg","vote_average":8.4},{"id":121,"title":"指环王：双塔奇兵","original_title":"The Two Towers","release_date":"2002-12-18","poster_path":"/p2.jpg","vote_average":8.4}]}"#)
            }
            if url.path == "/3/collection/119", lang == "en-US" {
                return Self.makeJSONResponse(url: url, json: #"{"id":119,"name":"The Lord of the Rings Collection","overview":"English fallback overview."}"#)
            }
            return Self.makeJSONResponse(url: url, statusCode: 404, json: "{}")
        }

        let service1 = TMDBCollectionService(
            session: Self.makeMockSession(), apiBaseURL: "https://\(host)/3",
            cacheFileURL: cacheFile, apiKeyProvider: { "test-api-key" }
        )

        let first = await service1.resolveCollectionForMovie(tmdbId: 120)
        #expect(first?.id == 119)
        #expect(first?.name == "指环王（系列）")
        #expect(first?.overview == "English fallback overview.")
        #expect(first?.parts.count == 2)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 3)

        await service1.flushNow()
        #expect(await service1.diskCacheSizeBytes() > 0)

        // Second actor instance loading the exact same disk cache must make 0 HTTP requests.
        MockTMDBRouter.shared.resetCounts(for: host)
        let service2 = TMDBCollectionService(
            session: Self.makeMockSession(), apiBaseURL: "https://\(host)/3",
            cacheFileURL: cacheFile, apiKeyProvider: { "test-api-key" }
        )
        #expect(await service2.resolveCollectionForMovie(tmdbId: 120) == first)
        #expect(await service2.resolveCollectionForMovie(tmdbId: 121) == first)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 0)
    }

    @Test func tmdbServiceNegativeCacheRoundTripAndTransientErrorDoesNotPoison() async throws {
        let host = "tmdb-neg-\(UUID().uuidString.lowercased()).mock"
        let (tempDir, cacheFile) = try Self.makeTempCacheFile()
        defer {
            MockTMDBRouter.shared.unregister(host: host)
            try? FileManager.default.removeItem(at: tempDir)
        }

        MockTMDBRouter.shared.register(host: host) { request in
            let url = request.url!
            if url.path == "/3/movie/27205" {
                return Self.makeJSONResponse(url: url, json: #"{"id":27205,"belongs_to_collection":null}"#)
            }
            if url.path == "/3/movie/50000" {
                return Self.makeJSONResponse(url: url, statusCode: 503, json: #"{"status_message":"overloaded"}"#)
            }
            return Self.makeJSONResponse(url: url, statusCode: 404, json: "{}")
        }

        let service1 = TMDBCollectionService(
            session: Self.makeMockSession(), apiBaseURL: "https://\(host)/3",
            cacheFileURL: cacheFile, apiKeyProvider: { "test-api-key" }
        )

        #expect(await service1.resolveCollectionForMovie(tmdbId: 27205) == nil)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 1)
        await service1.flushNow()

        // Second instance sees cached negative link -> 0 HTTP requests.
        MockTMDBRouter.shared.resetCounts(for: host)
        let service2 = TMDBCollectionService(
            session: Self.makeMockSession(), apiBaseURL: "https://\(host)/3",
            cacheFileURL: cacheFile, apiKeyProvider: { "test-api-key" }
        )
        #expect(await service2.resolveCollectionForMovie(tmdbId: 27205) == nil)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 0)

        // Transient 503 must NOT poison negative cache; second call retries HTTP.
        #expect(await service2.resolveCollectionForMovie(tmdbId: 50000) == nil)
        #expect(await service2.resolveCollectionForMovie(tmdbId: 50000) == nil)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 2)
    }

    @Test func tmdbServiceDiskCacheSizePruneAndClearBehavior() async throws {
        let host = "tmdb-prune-\(UUID().uuidString.lowercased()).mock"
        let (tempDir, cacheFile) = try Self.makeTempCacheFile()
        defer {
            MockTMDBRouter.shared.unregister(host: host)
            try? FileManager.default.removeItem(at: tempDir)
        }

        MockTMDBRouter.shared.register(host: host) { request in
            let url = request.url!
            switch url.path {
            case "/3/movie/10":
                return Self.makeJSONResponse(url: url, json: #"{"id":10,"belongs_to_collection":{"id":1001}}"#)
            case "/3/collection/1001":
                return Self.makeJSONResponse(url: url, json: #"{"id":1001,"name":"Series One","overview":"Overview One","parts":[{"id":10,"title":"M10"},{"id":11,"title":"M11"}]}"#)
            case "/3/movie/20":
                return Self.makeJSONResponse(url: url, json: #"{"id":20,"belongs_to_collection":{"id":1002}}"#)
            case "/3/collection/1002":
                return Self.makeJSONResponse(url: url, json: #"{"id":1002,"name":"Series Two","overview":"Overview Two","parts":[{"id":20,"title":"M20"},{"id":21,"title":"M21"}]}"#)
            default:
                return Self.makeJSONResponse(url: url, statusCode: 404, json: "{}")
            }
        }

        let service = TMDBCollectionService(
            session: Self.makeMockSession(), apiBaseURL: "https://\(host)/3",
            cacheFileURL: cacheFile, apiKeyProvider: { "test-api-key" }
        )

        #expect(await service.diskCacheSizeBytes() == 0)
        #expect(await service.resolveCollectionForMovie(tmdbId: 10)?.id == 1001)
        #expect(await service.resolveCollectionForMovie(tmdbId: 20)?.id == 1002)
        await service.flushNow()

        let sizeBeforePrune = await service.diskCacheSizeBytes()
        #expect(sizeBeforePrune > 0)

        // Prune with maxBytes = 1 removes oldest half (1001), keeping 1002.
        await service.pruneIfNeeded(maxBytes: 1)
        let sizeAfterHalfPrune = await service.diskCacheSizeBytes()
        #expect(sizeAfterHalfPrune > 0 && sizeAfterHalfPrune < sizeBeforePrune)

        // Movie 20 (collection 1002) still hits cache with 0 HTTP requests; movie 10 must re-fetch.
        MockTMDBRouter.shared.resetCounts(for: host)
        #expect(await service.resolveCollectionForMovie(tmdbId: 20)?.id == 1002)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 0)
        #expect(await service.resolveCollectionForMovie(tmdbId: 10)?.id == 1001)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 2)

        // Prune with maxBytes = 0 clears all cached entries on disk.
        await service.pruneIfNeeded(maxBytes: 0)
        MockTMDBRouter.shared.resetCounts(for: host)
        #expect(await service.resolveCollectionForMovie(tmdbId: 20)?.id == 1002)
        #expect(MockTMDBRouter.shared.requestCount(for: host) == 2)

        // clearCache deletes the file completely.
        await service.flushNow()
        #expect(await service.diskCacheSizeBytes() > 0)
        await service.clearCache()
        #expect(await service.diskCacheSizeBytes() == 0)
    }

    // MARK: 6. EmbyClient.makeImageRequest Same-Origin Auth Security

    @Test func makeImageRequestAttachesAuthOnlyForSameOriginServer() {
        let server = EmbyServerConfig(
            name: "Private Emby", type: .emby, host: "emby.example.com", port: 8096,
            isHttps: true, username: "alice", accessToken: "secret-emby-token-xyz", userId: "user-42"
        )

        let sameOriginURL = URL(string: "https://emby.example.com:8096/Items/101/Images/Primary?tag=abc")!
        let sameOriginReq = EmbyClient.shared.makeImageRequest(url: sameOriginURL, server: server)
        #expect(sameOriginReq.value(forHTTPHeaderField: "X-Emby-Token") == "secret-emby-token-xyz")
        let embyAuth = sameOriginReq.value(forHTTPHeaderField: "X-Emby-Authorization")
        #expect(embyAuth != nil)
        #expect(embyAuth?.contains("secret-emby-token-xyz") == true)
        #expect(embyAuth?.contains("user-42") == true)
        #expect(sameOriginReq.value(forHTTPHeaderField: "Authorization") == embyAuth)
        #expect(sameOriginReq.value(forHTTPHeaderField: "User-Agent") != nil)

        // External TMDB image URL must never receive Emby auth headers.
        let tmdbURL = URL(string: "https://image.tmdb.org/t/p/w500/test.jpg")!
        let externalReq = EmbyClient.shared.makeImageRequest(url: tmdbURL, server: server)
        #expect(externalReq.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(externalReq.value(forHTTPHeaderField: "X-Emby-Authorization") == nil)
        #expect(externalReq.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(externalReq.value(forHTTPHeaderField: "User-Agent") != nil)

        // Lookalike subdomain must also never receive Emby auth headers.
        let lookalikeURL = URL(string: "https://evil.emby.example.com/Items/101/Images/Primary")!
        let lookalikeReq = EmbyClient.shared.makeImageRequest(url: lookalikeURL, server: server)
        #expect(lookalikeReq.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(lookalikeReq.value(forHTTPHeaderField: "X-Emby-Authorization") == nil)
        #expect(lookalikeReq.value(forHTTPHeaderField: "Authorization") == nil)
    }
}
