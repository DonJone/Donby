import Foundation
import Security
import Testing
@testable import DonbyCore
@testable import DonbyNetwork
#if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
@testable import DonbyUHDModule
#endif

private final class StubVaultBackend: ServerCredentialVaultBackend {
    var readResult: VaultReadResult
    var writeCount = 0
    var deleteCount = 0
    var lastWrittenData: Data?

    init(readResult: VaultReadResult) {
        self.readResult = readResult
    }

    func readVaultData() -> VaultReadResult {
        readResult
    }

    func writeVaultData(_ data: Data) -> Int32 {
        writeCount += 1
        lastWrittenData = data
        return errSecSuccess
    }

    func deleteVaultData() -> Int32 {
        deleteCount += 1
        return errSecSuccess
    }
}

@Suite("Denoised Audit Hardening Tests", .serialized)
struct DenoisedAuditHardeningTests {
    @Test func safeNumericIntAndInt64EdgeCases() {
        #expect(DonbySafeNumeric.int(from: .nan, fallback: 42) == 42)
        #expect(DonbySafeNumeric.int(from: .infinity, fallback: -7) == -7)
        #expect(DonbySafeNumeric.int(from: -.infinity, fallback: 9) == 9)
        #expect(DonbySafeNumeric.int(from: Double(Int.max)) == Int.max)
        #expect(DonbySafeNumeric.int(from: Double(Int.min)) == Int.min)
        #expect(DonbySafeNumeric.int(from: -9.223372036854776e18) == Int.min)
        #expect(DonbySafeNumeric.int(from: 9.223372036854776e18) == Int.max)
        #expect(DonbySafeNumeric.int(from: 50.9, min: 100, max: 10) == 50)
        #expect(DonbySafeNumeric.int(from: 5.0, min: 100, max: 10) == 10)
        #expect(DonbySafeNumeric.int(from: 200.0, min: 100, max: 10) == 100)
        #expect(DonbySafeNumeric.int(from: .nan, fallback: 0, min: 10, max: 20) == 10)

        #expect(DonbySafeNumeric.int64(from: .nan, fallback: 42) == 42)
        #expect(DonbySafeNumeric.int64(from: .infinity, fallback: -7) == -7)
        #expect(DonbySafeNumeric.int64(from: -.infinity, fallback: 9) == 9)
        #expect(DonbySafeNumeric.int64(from: Double(Int64.max)) == Int64.max)
        #expect(DonbySafeNumeric.int64(from: Double(Int64.min)) == Int64.min)
        #expect(DonbySafeNumeric.int64(from: -9.223372036854776e18) == Int64.min)
        #expect(DonbySafeNumeric.int64(from: 9.223372036854776e18) == Int64.max)
        #expect(DonbySafeNumeric.int64(from: 12.7, min: 20, max: 5) == 12)
        #expect(DonbySafeNumeric.int64(from: -50.0, min: 10, max: 5) == 5)
        #expect(DonbySafeNumeric.int64(from: 50.0, min: 10, max: 5) == 10)
        #expect(DonbySafeNumeric.int64(from: .nan, fallback: 100, min: 10, max: 20) == 20)
    }

    @Test func castSubtitleConverterHandlesMalformedAndOverflowTimestamps() {
        let malformedSRT = """
        1
        0:00:.50 --> 0:00:02.00
        Bad empty seconds

        2
        00:00: --> 00:00:02,000
        Missing seconds

        3
        999999999999999:00:00,000 --> 999999999999999:00:05,000
        Overflow hours
        """
        let vtt = CastSubtitleConverter.convertToWebVTT(text: malformedSRT, fileExtension: "srt")
        #expect(vtt.hasPrefix("WEBVTT"))
        #expect(!vtt.contains("Bad empty seconds"))
        #expect(!vtt.contains("Missing seconds"))
        #expect(!vtt.contains("Overflow hours"))

        let ass = CastSubtitleConverter.convertToASS(text: malformedSRT, fileExtension: "srt")
        #expect(ass.isEmpty)
    }

    @Test func watchPartyClockEstimatorAndSyncEngineHandleExtremeTimestamps() {
        var estimator = WatchPartyClockOffsetEstimator()
        estimator.recordSample(clientSendMs: Int64.min, serverNowMs: 0, clientReceiveMs: Int64.max)
        #expect(estimator.sampleCount == 0)

        estimator.recordSample(clientSendMs: Int64.max - 10, serverNowMs: Int64.max, clientReceiveMs: Int64.max)
        #expect(estimator.sampleCount == 0)

        estimator.recordSample(clientSendMs: Int64.min, serverNowMs: Int64.min, clientReceiveMs: Int64.min + 10)
        #expect(estimator.sampleCount == 0)

        estimator.recordSample(clientSendMs: 1_000, serverNowMs: 1_500, clientReceiveMs: 1_040)
        #expect(estimator.sampleCount == 1)
        #expect(estimator.clockOffsetMs.isFinite)

        var engine = WatchPartySyncEngine()
        let actions = engine.reconcile(
            localPosition: 10,
            localPaused: false,
            localRate: 1.0,
            remotePosition: 12,
            remoteRate: 1.0,
            remoteState: .playing,
            remoteUpdatedAtMs: Int64.min,
            remoteEpoch: 1,
            nowMonotonicMs: 1_000,
            nowWallMs: Int64.max,
            clockOffsetMs: 0,
            estimatedRttMs: 20,
            forceSeek: false
        )
        #expect(actions.effectiveDriftSeconds.isFinite)
    }

    @Test func danmakuCommentParserRejectsNonFiniteTimesAndAllowsDuplicates() {
        #expect(DanmakuCommentParser.parseDandanPlayComment(cid: 1, p: "nan,1,16777215", m: "hello", fallbackIndex: 0) == nil)
        #expect(DanmakuCommentParser.parseDandanPlayComment(cid: 2, p: "inf,1,16777215", m: "hello", fallbackIndex: 1) == nil)
        #expect(DanmakuCommentParser.parseDandanPlayComment(cid: 3, p: "-1.5,1,16777215", m: "hello", fallbackIndex: 2) == nil)

        let xml = """
        <i>
        <d p="nan,1,25,16777215">bad-nan</d>
        <d p="inf,1,25,16777215">bad-inf</d>
        <d p="2.0,1,25,16777215">dup</d>
        <d p="2.0,1,25,16777215">dup</d>
        </i>
        """
        let parsed = DanmakuCommentParser.parseBilibiliXML(Data(xml.utf8))
        #expect(parsed.count == 2)
        #expect(parsed.allSatisfy { $0.timeSeconds == 2.0 && $0.text == "dup" })
    }

    @Test func homeHeroCuratorHandlesDuplicateLibraryViewIds() {
        let view1 = EmbyItem(id: "dup-lib", name: "Movies", type: "CollectionFolder")
        let view2 = EmbyItem(id: "dup-lib", name: "Movies Mirror", type: "CollectionFolder")
        let movie = EmbyItem(
            id: "m1",
            name: "The Godfather",
            type: "Movie",
            communityRating: 9.2,
            productionYear: 1972
        )
        let selected = HomeHeroCurator.selectHeroItems(
            libraryViews: [view1, view2],
            latestByLibrary: ["dup-lib": [movie]],
            maxCount: 4,
            referenceYear: 2026
        )
        #expect(!selected.isEmpty)
        #expect(selected.contains(where: { $0.id == "m1" }))
    }

    @Test func embyServerConfigMergeExtDomainsHandlesDuplicateURLs() {
        let selectedId = UUID()
        let manual = ServerLineInfo(name: "Manual", url: "https://line1.example.com/", isAutoSynced: false)
        let auto1 = ServerLineInfo(name: "Auto 1", url: "https://line2.example.com", isAutoSynced: true)
        let auto2 = ServerLineInfo(id: selectedId, name: "Auto 2", url: "https://line2.example.com/", isAutoSynced: true)
        var server = EmbyServerConfig(
            name: "Test",
            host: "main.example.com",
            username: "u",
            selectedLineId: selectedId,
            backupLines: [manual, auto1, auto2]
        )
        server.mergeExtDomains([
            EmbyExtDomainItem(name: "Dup Manual", url: "https://line1.example.com"),
            EmbyExtDomainItem(name: "Updated Auto", url: "https://line2.example.com"),
            EmbyExtDomainItem(name: "Dup Auto", url: "https://line2.example.com/")
        ])
        #expect(server.backupLines.count == 2)
        #expect(server.backupLines.contains(where: { $0.id == selectedId && $0.name == "Updated Auto" }))
        #expect(server.backupLines.contains(where: { !$0.isAutoSynced && $0.name == "Manual" }))
    }

    @Test func pruneEmptyFolderArtworkAndDirsProtectsUnknownHiddenAndSymlinkEntries() throws {
        let fm = FileManager.default
        DonbyOfflineLibraryStorage.ensureRootDirectories()
        let root = DonbyOfflineLibraryStorage.moviesDonbyRootURL
        let token = UUID().uuidString

        // (a) Folder containing only Donby-managed artwork should be deleted.
        let artworkOnly = root.appendingPathComponent("prune-art-\(token)", isDirectory: true)
        try fm.createDirectory(at: artworkOnly, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: artworkOnly.appendingPathComponent("poster.jpg"))
        try Data("{}".utf8).write(to: artworkOnly.appendingPathComponent("donby.series.json"))
        DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: artworkOnly, seriesFolder: nil)
        #expect(!fm.fileExists(atPath: artworkOnly.path))

        // (b1) Folder containing an unknown user file must NOT be deleted.
        let withNotes = root.appendingPathComponent("prune-notes-\(token)", isDirectory: true)
        try fm.createDirectory(at: withNotes, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: withNotes.appendingPathComponent("poster.jpg"))
        try Data("keep".utf8).write(to: withNotes.appendingPathComponent("notes.txt"))
        DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: withNotes, seriesFolder: nil)
        #expect(fm.fileExists(atPath: withNotes.path))
        #expect(fm.fileExists(atPath: withNotes.appendingPathComponent("poster.jpg").path))
        #expect(fm.fileExists(atPath: withNotes.appendingPathComponent("notes.txt").path))
        try? fm.removeItem(at: withNotes)

        // (b2) Folder containing a hidden file must NOT be deleted.
        let withHidden = root.appendingPathComponent("prune-hidden-\(token)", isDirectory: true)
        try fm.createDirectory(at: withHidden, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: withHidden.appendingPathComponent("poster.jpg"))
        try Data("1".utf8).write(to: withHidden.appendingPathComponent(".keep"))
        DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: withHidden, seriesFolder: nil)
        #expect(fm.fileExists(atPath: withHidden.path))
        #expect(fm.fileExists(atPath: withHidden.appendingPathComponent(".keep").path))
        try? fm.removeItem(at: withHidden)

        // (b3) Folder containing a symlink (even named poster.jpg) must NOT be deleted.
        let withSymlink = root.appendingPathComponent("prune-sym-\(token)", isDirectory: true)
        let targetFile = root.appendingPathComponent("target-\(token).jpg")
        try fm.createDirectory(at: withSymlink, withIntermediateDirectories: true)
        try Data("real".utf8).write(to: targetFile)
        try fm.createSymbolicLink(at: withSymlink.appendingPathComponent("poster.jpg"), withDestinationURL: targetFile)
        DonbyOfflineLibraryStorage.pruneEmptyFolderArtworkAndDirs(startingAt: withSymlink, seriesFolder: nil)
        #expect(fm.fileExists(atPath: withSymlink.path))
        #expect(fm.fileExists(atPath: targetFile.path))
        try? fm.removeItem(at: withSymlink)
        try? fm.removeItem(at: targetFile)
    }

    @Test func traktCredentialStoreDoesNotOverwriteCorruptVaultOnClearTokens() {
        let backend = StubVaultBackend(readResult: .found(Data("{corrupt-json".utf8)))
        let store = TraktCredentialStore(backend: backend)

        let result = store.loadResult()
        #expect(result == .failure("decode_failed"))

        let cleared = store.clearTokensKeepingAppCredentials()
        #expect(cleared == TraktAuthCredentials())
        #expect(backend.writeCount == 0)
        #expect(backend.deleteCount == 0)
    }

    #if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
    @MainActor
    @Test func uhdTrafficSummaryAndWatchPartySessionHandleEdgeCases() {
        let negativeUsed = UHDTrafficSummary(
            displayUnlimitedTraffic: false,
            usedBytes: -100,
            limitBytes: 1_000,
            updatedAt: "2026-12-28T00:00:00Z"
        )
        #expect(negativeUsed.remainingBytes == 0)
        #expect(negativeUsed.usageFraction == 0.0)

        let overLimit = UHDTrafficSummary(
            displayUnlimitedTraffic: false,
            usedBytes: 2_500,
            limitBytes: 1_000,
            updatedAt: "2026-12-28T00:00:00Z"
        )
        #expect(overLimit.remainingBytes == 0)
        #expect(overLimit.usageFraction == 1.0)

        let unlimited = UHDTrafficSummary(
            displayUnlimitedTraffic: true,
            usedBytes: 500,
            limitBytes: 1_000,
            updatedAt: "2026-12-28T00:00:00Z"
        )
        #expect(unlimited.remainingBytes == 0)
        #expect(unlimited.usageFraction == 0.0)

        let server = EmbyServerConfig(name: "UHD", host: "uhd.example.com", username: "u")
        let session = UHDWatchPartySession(server: server, roomId: "r-1")
        #expect(session.estimatedServerNowMs > 0)
    }
    #endif
}
