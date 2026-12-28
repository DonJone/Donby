#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import Foundation
import Testing
import DonbyCore
import DonbyMTVModule

@Suite("MTV Artist Resolver & Metadata Management Tests")
struct MTVArtistResolverTests {
    @Test("Rejects server names, pure digits, and leading bullets as artists")
    func rejectsServerNamesAndNoise() {
        #expect(MTVArtistResolver.sanitizeCandidate("UHDNow", blockedSourceNames: ["UHDNow"]) == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("Emby") == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("5") == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("5x20") == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("2024") == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("Apple Music 现场") == nil)
        #expect(MTVArtistResolver.sanitizeCandidate("•Descendants") == "Descendants")
    }

    @Test("Extracts real artists from real-world concert titles")
    func extractsRealConcertArtists() {
        let yorushika = MTVArtistResolver.extractArtist(fromTitle: "夜鹿：「盗作」演唱会", blockedSourceNames: ["UHDNow"])
        #expect(yorushika.artist == "夜鹿 (Yorushika)")

        let radwimps = MTVArtistResolver.extractArtist(fromTitle: "RADWIMPS 20 周年巡回演唱会", blockedSourceNames: ["UHDNow"])
        #expect(radwimps.artist == "RADWIMPS")

        let gaga = MTVArtistResolver.extractArtist(fromTitle: "Apple Music 现场：Lady Gaga MAYHEM Live", blockedSourceNames: ["UHDNow"])
        #expect(gaga.artist == "Lady Gaga")

        let clapton = MTVArtistResolver.extractArtist(fromTitle: "埃里克·克莱普顿 - 十字路口", blockedSourceNames: ["UHDNow"])
        #expect(clapton.artist == "Eric Clapton")

        let numericLeft = MTVArtistResolver.extractArtist(fromTitle: "5 - 名为“岚”的时间", blockedSourceNames: ["UHDNow"])
        #expect(numericLeft.artist != "5")

        let ambiguous = MTVArtistResolver.extractArtist(fromTitle: "不再陌生", blockedSourceNames: ["UHDNow"])
        #expect(ambiguous.artist == nil)
    }

    @Test("Marks unresolved items cleanly as unmatched instead of using server name")
    func marksUnresolvedAsUnmatched() {
        let raw = MTVMediaItem(
            id: "uhd:1",
            sourceId: "uhd:srv",
            sourceKind: .uhd,
            sourceName: "UHDNow",
            contentKind: .concert,
            title: "不再陌生",
            artist: "UHDNow"
        )
        let resolved = MTVArtistResolver.resolveItem(raw)
        #expect(resolved.artist.isEmpty)
        #expect(resolved.artistConfidence == .unmatched)
    }

    @Test("Manual override and artist alias store persist and win resolution priority")
    func manualOverrideAndAliasPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtv-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MTVMetadataOverrideStore(baseDirectoryURL: tempDir)
        store.setOverride(MTVItemMetadataOverride(
            itemId: "uhd:99",
            title: "别为往事懊恼",
            artist: "绿洲乐队",
            album: "Supersonic",
            year: 2016,
            contentKind: .concert
        ))
        store.setArtistAlias(from: "绿洲乐队", to: "Oasis")

        let reloaded = MTVMetadataOverrideStore(baseDirectoryURL: tempDir)
        let raw = MTVMediaItem(
            id: "uhd:99",
            sourceId: "uhd:srv",
            sourceKind: .uhd,
            sourceName: "UHDNow",
            contentKind: .concert,
            title: "别为往事懊恼",
            artist: ""
        )
        let resolved = MTVArtistResolver.resolveItem(
            raw,
            override: reloaded.override(for: raw.id),
            userAliases: reloaded.artistAliases()
        )
        #expect(resolved.artist == "Oasis")
        #expect(resolved.album == "Supersonic")
        #expect(resolved.year == 2016)
        #expect(resolved.artistConfidence == .userManual)
    }
}
#endif
