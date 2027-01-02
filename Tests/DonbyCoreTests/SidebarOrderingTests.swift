import Foundation
import Testing
@testable import DonbyCore

@Suite("Sidebar Ordering & Pinning Tests")
struct SidebarOrderingTests {
    private func makeServer(
        name: String,
        host: String = "example.com",
        isPinned: Bool = false,
        isEncrypted: Bool = false
    ) -> EmbyServerConfig {
        EmbyServerConfig(
            name: name,
            host: host,
            username: "user_\(name)",
            isEncrypted: isEncrypted,
            isPinned: isPinned
        )
    }

    @Test func embyServerConfigBackwardCompatibleIsPinnedDecodingAndRoundTrip() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Emby",
          "host": "emby.example.com",
          "port": 443,
          "isHttps": true,
          "username": "alice"
        }
        """.data(using: .utf8)!

        let decodedLegacy = try JSONDecoder().decode(EmbyServerConfig.self, from: legacyJSON)
        #expect(decodedLegacy.isPinned == false)
        #expect(decodedLegacy.name == "Legacy Emby")

        var pinned = decodedLegacy
        pinned.isPinned = true
        let encoded = try JSONEncoder().encode(pinned)
        let roundTripped = try JSONDecoder().decode(EmbyServerConfig.self, from: encoded)
        #expect(roundTripped.isPinned == true)
        #expect(roundTripped.id == decodedLegacy.id)
    }

    @Test func normalizedServersPlacesPinnedFirstPreservingRelativeOrder() {
        let a = makeServer(name: "A", isPinned: false)
        let b = makeServer(name: "B", isPinned: true)
        let c = makeServer(name: "C", isPinned: false)
        let d = makeServer(name: "D", isPinned: true)

        let normalized = SidebarOrderingPolicy.normalizedServers([a, b, c, d])
        #expect(normalized.map(\.name) == ["B", "D", "A", "C"])
        #expect(normalized.map(\.isPinned) == [true, true, false, false])
    }

    @Test func toggleServerPinPlacesNewlyPinnedAtEndOfPinnedAndUnpinnedAtTopOfUnpinned() {
        let p1 = makeServer(name: "P1", isPinned: true)
        let p2 = makeServer(name: "P2", isPinned: true)
        let u1 = makeServer(name: "U1", isPinned: false)
        let u2 = makeServer(name: "U2", isPinned: false)
        let u3 = makeServer(name: "U3", isPinned: false)

        let afterPin = SidebarOrderingPolicy.togglingServerPin(id: u2.id, in: [p1, p2, u1, u2, u3])
        #expect(afterPin.map(\.name) == ["P1", "P2", "U2", "U1", "U3"])
        #expect(afterPin.first(where: { $0.id == u2.id })?.isPinned == true)

        let afterUnpin = SidebarOrderingPolicy.togglingServerPin(id: p1.id, in: afterPin)
        #expect(afterUnpin.map(\.name) == ["P2", "U2", "P1", "U1", "U3"])
        #expect(afterUnpin.first(where: { $0.id == p1.id })?.isPinned == false)
    }

    @Test func movingServerReordersWithinSamePinZoneAndGuardsCrossZoneMoves() {
        let p1 = makeServer(name: "P1", isPinned: true)
        let p2 = makeServer(name: "P2", isPinned: true)
        let p3 = makeServer(name: "P3", isPinned: true)
        let u1 = makeServer(name: "U1", isPinned: false)
        let u2 = makeServer(name: "U2", isPinned: false)
        let u3 = makeServer(name: "U3", isPinned: false)
        let initial = [p1, p2, p3, u1, u2, u3]

        // Reorder within pinned zone (forward & backward)
        let movedPinnedForward = SidebarOrderingPolicy.movingServer(draggedId: p1.id, toTargetId: p3.id, in: initial)
        #expect(movedPinnedForward.map(\.name) == ["P2", "P3", "P1", "U1", "U2", "U3"])

        let movedPinnedBackward = SidebarOrderingPolicy.movingServer(draggedId: p1.id, toTargetId: p2.id, in: movedPinnedForward)
        #expect(movedPinnedBackward.map(\.name) == ["P1", "P2", "P3", "U1", "U2", "U3"])

        // Reorder within unpinned zone (forward & backward)
        let movedUnpinnedForward = SidebarOrderingPolicy.movingServer(draggedId: u1.id, toTargetId: u3.id, in: initial)
        #expect(movedUnpinnedForward.map(\.name) == ["P1", "P2", "P3", "U2", "U3", "U1"])

        let movedUnpinnedBackward = SidebarOrderingPolicy.movingServer(draggedId: u1.id, toTargetId: u2.id, in: movedUnpinnedForward)
        #expect(movedUnpinnedBackward.map(\.name) == ["P1", "P2", "P3", "U1", "U2", "U3"])

        // Cross-zone guard: unpinned dragged onto pinned clamps to top of unpinned without flipping isPinned
        let crossUnpinnedToPinned = SidebarOrderingPolicy.movingServer(draggedId: u3.id, toTargetId: p1.id, in: initial)
        #expect(crossUnpinnedToPinned.map(\.name) == ["P1", "P2", "P3", "U3", "U1", "U2"])
        #expect(crossUnpinnedToPinned.first(where: { $0.id == u3.id })?.isPinned == false)

        // Already at top of unpinned -> no-op
        let alreadyTopUnpinned = SidebarOrderingPolicy.movingServer(draggedId: u1.id, toTargetId: p2.id, in: initial)
        #expect(alreadyTopUnpinned.map(\.name) == ["P1", "P2", "P3", "U1", "U2", "U3"])

        // Cross-zone guard: pinned dragged onto unpinned clamps to end of pinned without flipping isPinned
        let crossPinnedToUnpinned = SidebarOrderingPolicy.movingServer(draggedId: p1.id, toTargetId: u2.id, in: initial)
        #expect(crossPinnedToUnpinned.map(\.name) == ["P2", "P3", "P1", "U1", "U2", "U3"])
        #expect(crossPinnedToUnpinned.first(where: { $0.id == p1.id })?.isPinned == true)
    }

    @Test func movingVisibleServerPreservesHiddenEncryptedServersWithoutLoss() {
        let pVis1 = makeServer(name: "PVis1", isPinned: true)
        let pEnc = makeServer(name: "PEnc", isPinned: true, isEncrypted: true)
        let pVis2 = makeServer(name: "PVis2", isPinned: true)
        let uVis1 = makeServer(name: "UVis1", isPinned: false)
        let uEnc = makeServer(name: "UEnc", isPinned: false, isEncrypted: true)
        let uVis2 = makeServer(name: "UVis2", isPinned: false)

        let list = [pVis1, pEnc, pVis2, uVis1, uEnc, uVis2]

        // Visible pinned reorder: PVis1 -> PVis2 keeps PEnc in pinned zone
        let afterPinnedMove = SidebarOrderingPolicy.movingServer(draggedId: pVis1.id, toTargetId: pVis2.id, in: list)
        #expect(afterPinnedMove.count == 6)
        #expect(afterPinnedMove.map(\.name) == ["PEnc", "PVis2", "PVis1", "UVis1", "UEnc", "UVis2"])
        #expect(afterPinnedMove.first(where: { $0.id == pEnc.id })?.isPinned == true)

        // Visible unpinned reorder: UVis2 -> UVis1 keeps UEnc in unpinned zone
        let afterUnpinnedMove = SidebarOrderingPolicy.movingServer(draggedId: uVis2.id, toTargetId: uVis1.id, in: afterPinnedMove)
        #expect(afterUnpinnedMove.count == 6)
        #expect(afterUnpinnedMove.map(\.name) == ["PEnc", "PVis2", "PVis1", "UVis2", "UVis1", "UEnc"])
        #expect(afterUnpinnedMove.first(where: { $0.id == uEnc.id })?.isPinned == false)
    }

    @Test func sidebarTabReconciliationDropsUnknownAndAppendsMissingCases() {
        let reconciled = SidebarOrderingPolicy.reconciledTabOrder(
            storedOrderRaw: ["settings", "unknown_legacy_tab", "files", "files", "search"],
            pinnedRaw: ["files", "bogus_pin"]
        )
        #expect(reconciled.pinned == [.files])
        #expect(reconciled.order == [.files, .settings, .search, .servers, .records, .downloads, .iptv])
    }

    @Test func sidebarTabPinMoveAndUserDefaultsPersistenceReset() {
        let suiteName = "donby.test.sidebar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = SidebarOrderingPolicy.loadSidebarTabLayout(from: defaults)
        #expect(initial.order == MainNavigationTab.allCases)
        #expect(initial.pinned.isEmpty)
        #expect(!SidebarOrderingPolicy.hasCustomSidebarTabLayout(order: initial.order, pinned: initial.pinned))

        let pin1 = SidebarOrderingPolicy.togglingTabPin(.downloads, order: initial.order, pinned: initial.pinned)
        let pin2 = SidebarOrderingPolicy.togglingTabPin(.settings, order: pin1.order, pinned: pin1.pinned)
        #expect(pin2.pinned == [.downloads, .settings])
        #expect(pin2.order.prefix(2) == [.downloads, .settings])

        // Move within pinned zone
        let movedPinned = SidebarOrderingPolicy.movingTab(
            dragged: .settings,
            toTarget: .downloads,
            order: pin2.order,
            pinned: pin2.pinned
        )
        #expect(movedPinned.prefix(2) == [.settings, .downloads])

        // Cross-zone guard: unpinned tab dragged onto pinned tab clamps to start of unpinned
        let crossMoved = SidebarOrderingPolicy.movingTab(
            dragged: .iptv,
            toTarget: .settings,
            order: movedPinned,
            pinned: pin2.pinned
        )
        #expect(crossMoved == [.settings, .downloads, .iptv, .search, .servers, .files, .records])

        SidebarOrderingPolicy.saveSidebarTabLayout(order: crossMoved, pinned: pin2.pinned, to: defaults)
        let reloaded = SidebarOrderingPolicy.loadSidebarTabLayout(from: defaults)
        #expect(reloaded.order == crossMoved)
        #expect(reloaded.pinned == [.settings, .downloads])
        #expect(SidebarOrderingPolicy.hasCustomSidebarTabLayout(order: reloaded.order, pinned: reloaded.pinned))

        let reset = SidebarOrderingPolicy.resetSidebarTabLayout(in: defaults)
        #expect(reset.order == MainNavigationTab.allCases)
        #expect(reset.pinned.isEmpty)
        #expect(defaults.stringArray(forKey: SidebarOrderingPolicy.sidebarTabOrderKey) == nil)
        #expect(defaults.stringArray(forKey: SidebarOrderingPolicy.pinnedSidebarTabsKey) == nil)
    }

    @Test func serverDisambiguationDistinguishesMultipleAccountsByUsername() {
        let srvA = EmbyServerConfig(name: "CloudMedia", type: .jellyfin, host: "jf.example.com", username: "alice")
        let srvB = EmbyServerConfig(name: "CloudMedia", type: .jellyfin, host: "jf.example.com", username: "bob")
        let emby = EmbyServerConfig(name: "HomeEmby", type: .emby, host: "emby.example.com", username: "alice")
        let servers = [srvA, srvB, emby]

        #expect(srvA.disambiguationSubtitle(in: servers) == "alice")
        #expect(srvB.disambiguationSubtitle(in: servers) == "bob")
        #expect(emby.disambiguationSubtitle(in: servers) == nil)

        #expect(srvA.disambiguatedDisplayTitle(in: servers) == "CloudMedia (alice)")
        #expect(srvB.disambiguatedDisplayTitle(in: servers) == "CloudMedia (bob)")
        #expect(emby.disambiguatedDisplayTitle(in: servers) == "HomeEmby")
    }

    @Test func serverDisambiguationHandlesMixedTypesAndIdenticalUsernames() {
        let embyMedia = EmbyServerConfig(name: "Media", type: .emby, host: "a.example.com", username: "user")
        let jellyfinMedia = EmbyServerConfig(name: "Media", type: .jellyfin, host: "b.example.com", username: "user")
        let mixed = [embyMedia, jellyfinMedia]
        #expect(embyMedia.disambiguatedDisplayTitle(in: mixed) == "Media (Emby)")
        #expect(jellyfinMedia.disambiguatedDisplayTitle(in: mixed) == "Media (Jellyfin)")

        let jf1 = EmbyServerConfig(name: "CloudMedia", type: .jellyfin, host: "jf.example.com", username: "")
        let jf2 = EmbyServerConfig(name: "CloudMedia", type: .jellyfin, host: "jf.example.com", username: "")
        let emptyUsers = [jf1, jf2]
        #expect(jf1.disambiguatedDisplayTitle(in: emptyUsers) != jf2.disambiguatedDisplayTitle(in: emptyUsers))
    }
}
