import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

@Suite("Cross-Server Person & Avatar Tests", .serialized)
struct PersonCrossServerTests {
    @Test func personNameNormalizerHandlesWhitespaceCaseDiacriticsAndCJK() {
        #expect(PersonNameNormalizer.normalize("  Tom   Hanks ") == "tom hanks")
        #expect(PersonNameNormalizer.normalize("TOM HANKS") == "tom hanks")
        #expect(PersonNameNormalizer.normalize("Timothée Chalamet") == PersonNameNormalizer.normalize("Timothee Chalamet"))
        #expect(PersonNameNormalizer.normalize("  梁朝伟  ") == "梁朝伟")
        #expect(PersonNameNormalizer.normalize("   ") == "")
    }

    @Test func serverIsLoggedInRequiresHostAndToken() {
        let loggedIn = EmbyServerConfig(
            name: "Emby A",
            type: .emby,
            host: "emby-a.example.com",
            username: "alice",
            accessToken: "tok-a",
            userId: "u-1"
        )
        let missingToken = EmbyServerConfig(
            name: "Emby B",
            type: .emby,
            host: "emby-b.example.com",
            username: "bob",
            accessToken: "",
            userId: "u-2"
        )
        let missingHost = EmbyServerConfig(
            name: "Empty",
            type: .emby,
            host: "   ",
            username: "charlie",
            accessToken: "tok-c",
            userId: "u-3"
        )
        #expect(loggedIn.isLoggedIn)
        #expect(!missingToken.isLoggedIn)
        #expect(!missingHost.isLoggedIn)
    }

    @Test func orderedLoggedInServersPutsSourceFirstAndSkipsLoggedOut() {
        let srvA = EmbyServerConfig(name: "A", type: .emby, host: "a.example.com", username: "a", accessToken: "ta", userId: "1")
        let srvB = EmbyServerConfig(name: "B", type: .jellyfin, host: "b.example.com", username: "b", accessToken: "tb", userId: "2")
        let srvOut = EmbyServerConfig(name: "Out", type: .emby, host: "c.example.com", username: "c", accessToken: "", userId: "3")

        let ordered = PersonCatalogService.orderedLoggedInServers(
            sourceServer: srvB,
            allServers: [srvA, srvB, srvOut]
        )
        #expect(ordered.map(\.id) == [srvB.id, srvA.id])
    }

    @Test func personAvatarIndexPrioritizesVerifiedHintThenLiveEmbyProbeAndPersists() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-person-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheFile = tempDir.appendingPathComponent("person_avatar_index_v1.json")

        let srvA = EmbyServerConfig(
            name: "Emby A",
            type: .emby,
            host: "a.example.com",
            username: "a",
            accessToken: "tok-a",
            userId: "u-a"
        )
        let srvB = EmbyServerConfig(
            name: "Emby B",
            type: .emby,
            host: "b.example.com",
            username: "b",
            accessToken: "tok-b",
            userId: "u-b"
        )
        let srvC = EmbyServerConfig(
            name: "Jellyfin C",
            type: .jellyfin,
            host: "c.example.com",
            username: "c",
            accessToken: "tok-c",
            userId: "u-c"
        )
        let srvLoggedOut = EmbyServerConfig(
            name: "Logged Out",
            type: .emby,
            host: "out.example.com",
            username: "d",
            accessToken: "",
            userId: "u-d"
        )

        let index = PersonAvatarIndex(cacheFileURL: cacheFile)
        await index.record(
            people: [
                EmbyPerson(id: "p-a-101", name: "Tom Hanks", role: "Forrest", type: "Actor", primaryImageTag: "tag-a-1")
            ],
            server: srvA
        )
        await index.flushNowForTesting()

        // Reload from disk in a fresh actor instance to verify persistence.
        let reloaded = PersonAvatarIndex(cacheFileURL: cacheFile)
        let knownId = await reloaded.knownPersonId(forName: "  tom  hanks ", serverId: srvA.id)
        #expect(knownId == "p-a-101")

        let candidates = await reloaded.fallbackCandidates(
            for: "TOM HANKS",
            excludingServerId: srvB.id,
            availableServers: [srvA, srvB, srvC, srvLoggedOut],
            maxWidth: 260
        )

        // First candidate must be Server A's verified Items/{id}/Images/Primary with tag.
        #expect(candidates.count >= 2)
        #expect(candidates[0].server?.id == srvA.id)
        #expect(candidates[0].url.absoluteString.contains("/Items/p-a-101/Images/Primary"))
        #expect(candidates[0].url.absoluteString.contains("tag=tag-a-1"))

        // Server C should be included as a live /Persons/{name}/Images/Primary probe.
        #expect(candidates.contains(where: { $0.server?.id == srvC.id && $0.url.absoluteString.contains("/Persons/TOM%20HANKS/Images/Primary") }))

        // Server B (excluded) and Logged Out server must never appear.
        #expect(!candidates.contains(where: { $0.server?.id == srvB.id }))
        #expect(!candidates.contains(where: { $0.server?.id == srvLoggedOut.id }))

        #expect(await reloaded.diskCacheSizeBytes() > 0)
        await reloaded.clearCache()
        #expect(await reloaded.diskCacheSizeBytes() == 0)
        #expect(await reloaded.knownPersonId(forName: "Tom Hanks", serverId: srvA.id) == nil)
    }
}
