import Foundation
import Testing
@testable import DonbyCore
import DonbyNetwork

// Real Swift client <-> real local Node relay loopback tests. Boots the actual Node
// watch-party-relay as a subprocess (no mocks) and drives it with the real
// WatchPartyRelayClient, WatchPartySyncEngine, WatchPartyClockOffsetEstimator, and
// WatchPartyInviteParser.

@Suite("WatchParty Relay Loopback Tests", .serialized)
struct WatchPartyRelayLoopbackTests {

    final class NodeRelayProcess: @unchecked Sendable {
        let process: Process
        let baseURL: String

        private init(process: Process, baseURL: String) {
            self.process = process
            self.baseURL = baseURL
        }

        static func boot() async -> NodeRelayProcess? {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
            let tsx = root + "/workers/watch-party-relay/node_modules/.bin/tsx"
            let entry = root + "/workers/watch-party-relay/src/node/index.ts"
            guard FileManager.default.fileExists(atPath: tsx) else { return nil }

            for _ in 0..<5 {
                let port = Int.random(in: 20000..<40000)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: tsx)
                proc.arguments = [entry]
                proc.currentDirectoryURL = URL(fileURLWithPath: root + "/workers/watch-party-relay")
                var env = ProcessInfo.processInfo.environment
                env["PORT"] = String(port)
                env["HOST"] = "127.0.0.1"
                proc.environment = env
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                guard (try? proc.run()) != nil else { continue }

                let base = "http://127.0.0.1:\(port)"
                if await waitForHealth(base) { return NodeRelayProcess(process: proc, baseURL: base) }
                proc.terminate()
                proc.waitUntilExit()
            }
            return nil
        }

        func shutdown() {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        private static func waitForHealth(_ baseURL: String) async -> Bool {
            guard let url = URL(string: "\(baseURL)/v1/health") else { return false }
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if let (_, r) = try? await URLSession.shared.data(from: url),
                   (r as? HTTPURLResponse)?.statusCode == 200 { return true }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            return false
        }
    }

    actor EventRecorder {
        private(set) var events: [WatchPartyTransportEvent] = []
        func append(_ e: WatchPartyTransportEvent) { events.append(e) }
        func snapshot() -> [WatchPartyTransportEvent] { events }
    }

    @discardableResult
    func record(_ transport: WatchPartyRelayClient) -> EventRecorder {
        let r = EventRecorder()
        Task { for await e in transport.events { await r.append(e) } }
        return r
    }

    func waitFor(
        _ r: EventRecorder, _ seconds: Double = 5,
        afterIndex: Int = 0,
        match: @escaping (WatchPartyTransportEvent) -> Bool
    ) async -> WatchPartyTransportEvent? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let events = await r.snapshot()
            if events.count > afterIndex,
               let found = events[afterIndex...].first(where: match) {
                return found
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    @Test func inviteRoundTrip() {
        let shareText = WatchPartyInviteParser.makeShareText(
            title: "Test Night", roomCode: "ABCD1234", joinToken: "abc-XYZ_123-def",
            relayURL: "https://watchparty.donnny.dpdns.org"
        )
        let parsedFromShareText = WatchPartyInviteParser.parse(shareText)
        #expect(parsedFromShareText?.roomCode == "ABCD1234")
        #expect(parsedFromShareText?.joinToken == "abc-XYZ_123-def")

        let deepLink = WatchPartyInviteParser.makeDeepLink(roomCode: "ABCD1234", joinToken: "abc-XYZ_123-def")
        #expect(WatchPartyInviteParser.parse(deepLink)?.joinToken == "abc-XYZ_123-def")

        let hyphenatedToken = "abc-XYZ_123-def"
        let parsedPlain = WatchPartyInviteParser.parse("ABCD1234:\(hyphenatedToken)")
        #expect(parsedPlain?.roomCode == "ABCD1234")
        #expect(parsedPlain?.joinToken == hyphenatedToken)
    }

    @Test func hostAndGuestLifecycleAgainstRealRelay() async throws {
        guard let relay = await NodeRelayProcess.boot() else {
            Issue.record("Could not boot local Node relay subprocess — skipping.")
            return
        }
        defer { relay.shutdown() }

        let host = WatchPartyRelayClient()
        let guest = WatchPartyRelayClient()
        let hostR = record(host)
        let guestR = record(guest)

        let media = WatchPartyMediaDescriptor(
            itemId: "item-1", providerIds: ["tmdb": "603"], title: "The Matrix",
            localFilename: "/Users/alice/secret.mkv", tvdbId: "81189"
        )
        let hostSnap = try await host.createRoom(
            relayURL: relay.baseURL, displayName: "Alice", controlMode: .shared,
            pauseOnMemberBuffering: true, media: media
        )
        #expect(hostSnap.media?.localFilename == nil, "localFilename must be stripped (peerSafeCopy)")
        #expect(hostSnap.media?.tvdbId == "81189")

        // hostSnap.inviteCode is already the full "roomCode:joinToken" composite string
        // (server-side buildInviteCode) — pass it through as-is, do not re-wrap it.
        let guestSnap = try await guest.joinRoom(
            relayURL: relay.baseURL,
            inviteCode: hostSnap.inviteCode,
            displayName: "Bob"
        )
        #expect(guestSnap.roomCode == hostSnap.roomCode)

        #expect(await waitFor(hostR) { if case .connectionStateChanged(.connected) = $0 { true } else { false } } != nil)
        #expect(await waitFor(guestR) { if case .connectionStateChanged(.connected) = $0 { true } else { false } } != nil)

        let hostSeesGuest = await waitFor(hostR) { if case .snapshot(let s, _, _) = $0 { s.members.count >= 2 } else { false } }
        guard case .snapshot(let snapWithGuest, _, _) = hostSeesGuest ?? .error(""),
              let guestMember = snapWithGuest.members.first(where: { $0.role == .member }) else {
            Issue.record("Host never saw guest join"); return
        }

        // a04/a05 landed JSON {type:"ping",clientTimeMs} -> {type:"pong",clientTimeMs,serverTimeMs} on both
        // relays; .clockSync must now arrive live over the real wire (heartbeat fires every 5s).
        let clockSyncEvent = await waitFor(hostR, 7, match: { if case .clockSync = $0 { true } else { false } })
        #expect(clockSyncEvent != nil, "Live .clockSync should arrive from the real Node relay via ping/pong")
        var estimator = WatchPartyClockOffsetEstimator()
        if case .clockSync(let clientSendMs, let serverNowMs, let clientReceiveMs) = clockSyncEvent ?? .error("") {
            estimator.recordSample(clientSendMs: clientSendMs, serverNowMs: serverNowMs, clientReceiveMs: clientReceiveMs)
        } else {
            estimator.recordSample(clientSendMs: 1_000, serverNowMs: 1_050, clientReceiveMs: 1_040)
        }
        #expect(estimator.sampleCount == 1)
        #expect(estimator.estimatedRttMs >= 0 && estimator.estimatedRttMs < 2000)

        // room-state.ts applyStateUpdate only applies playbackRate for action=="rate" (and
        // positionSeconds for play/pause/seek) -- a single combined update ignores the other
        // field, so real clients must send them as separate messages.
        try await host.sendPlaybackUpdate(action: "rate", positionSeconds: nil, playbackRate: 1.5, media: nil, isBuffering: nil)
        try await host.sendPlaybackUpdate(action: "play", positionSeconds: 1200, playbackRate: nil, media: nil, isBuffering: nil)
        let playing = await waitFor(guestR) { if case .snapshot(let s, _, _) = $0 { s.playbackState == .playing && s.playbackRate == 1.5 } else { false } }
        if case .snapshot(let snap, _, _) = playing ?? .error("") {
            var engine = WatchPartySyncEngine()
            let actions = engine.reconcile(
                localPosition: 0, localPaused: true, localRate: 1.0,
                remotePosition: snap.positionSeconds, remoteRate: snap.playbackRate, remoteState: snap.playbackState,
                remoteUpdatedAtMs: Int64(Date().timeIntervalSince1970 * 1000), remoteEpoch: Int64(snap.epoch),
                nowMonotonicMs: Int64(ProcessInfo.processInfo.systemUptime * 1000),
                nowWallMs: Int64(Date().timeIntervalSince1970 * 1000), forceSeek: true
            )
            #expect(actions.seekTarget != nil)
            #expect(actions.targetRate == 1.5)
        } else {
            Issue.record("Guest never received host's playback update")
        }

        try await guest.sendChat("hello from bob")
        #expect(await waitFor(hostR) { if case .chatMessage(let m) = $0 { m.text == "hello from bob" } else { false } } != nil)

        try await guest.sendPlaybackUpdate(action: "buffering", positionSeconds: nil, playbackRate: nil, media: nil, isBuffering: true)
        #expect(await waitFor(hostR) { if case .snapshot(let s, _, _) = $0 { s.playbackState == .buffering } else { false } } != nil)
        try await host.resumeAnyway()
        #expect(await waitFor(hostR) { if case .snapshot(let s, _, _) = $0 { s.playbackState != .buffering } else { false } } != nil)

        try await host.sendRoomControl(action: "kick", controlMode: nil, locked: nil, targetMemberId: guestMember.id, pauseOnMemberBuffering: nil)
        let kickedClosed = await waitFor(guestR) { if case .closed(let code, _) = $0 { code == .kicked } else { false } }
        #expect(kickedClosed != nil, "Kicked guest should get terminal .closed(.kicked)")

        let postKickIndex = await guestR.snapshot().count
        try? await Task.sleep(nanoseconds: 800_000_000)
        #expect(
            await waitFor(guestR, 0.5, afterIndex: postKickIndex, match: {
                if case .connectionStateChanged(.reconnecting) = $0 { true }
                else if case .connectionStateChanged(.connecting) = $0 { true }
                else { false }
            }) == nil,
            "Kicked client must never reconnect after terminal .closed(.kicked)"
        )

        await host.disconnect()
        await guest.disconnect()
    }

    @Test func roomEndedClosesTerminallyWithNoReconnectLoop() async throws {
        guard let relay = await NodeRelayProcess.boot() else {
            Issue.record("Could not boot local Node relay subprocess — skipping.")
            return
        }
        defer { relay.shutdown() }

        let host = WatchPartyRelayClient()
        let guest = WatchPartyRelayClient()
        let hostR = record(host)
        let guestR = record(guest)

        let hostSnap = try await host.createRoom(
            relayURL: relay.baseURL, displayName: "Alice", controlMode: .shared,
            pauseOnMemberBuffering: true, media: nil
        )
        _ = try await guest.joinRoom(relayURL: relay.baseURL, inviteCode: hostSnap.inviteCode, displayName: "Bob")

        #expect(await waitFor(hostR) { if case .connectionStateChanged(.connected) = $0 { true } else { false } } != nil)
        #expect(await waitFor(guestR) { if case .connectionStateChanged(.connected) = $0 { true } else { false } } != nil)

        // Host explicitly ends the room: host disconnects locally cleanly (sending
        // room:end then tearing down its socket), while guest must observe both the
        // terminal .closed(.roomEnded) (4001) and app-level .roomEnded event, and
        // neither client must ever attempt to reconnect afterwards.
        await host.endRoom()

        let hostDisconnected = await waitFor(hostR) {
            if case .connectionStateChanged(.disconnected) = $0 { true } else { false }
        }
        let guestClosed = await waitFor(guestR) {
            if case .closed(let code, _) = $0 { code == .roomEnded } else { false }
        }
        #expect(hostDisconnected != nil, "Host should transition cleanly to .disconnected after ending the room")
        #expect(guestClosed != nil, "Guest should see terminal .closed(.roomEnded) after the host ends the room")
        #expect(await waitFor(guestR) { if case .roomEnded = $0 { true } else { false } } != nil)

        let postEndHostIndex = await hostR.snapshot().count
        let postEndGuestIndex = await guestR.snapshot().count
        try? await Task.sleep(nanoseconds: 800_000_000)
        #expect(
            await waitFor(hostR, 0.5, afterIndex: postEndHostIndex, match: {
                if case .connectionStateChanged(.reconnecting) = $0 { true }
                else if case .connectionStateChanged(.connecting) = $0 { true }
                else { false }
            }) == nil,
            "Host must never reconnect after ending the room"
        )
        #expect(
            await waitFor(guestR, 0.5, afterIndex: postEndGuestIndex, match: {
                if case .connectionStateChanged(.reconnecting) = $0 { true }
                else if case .connectionStateChanged(.connecting) = $0 { true }
                else { false }
            }) == nil,
            "Guest must never reconnect after terminal .closed(.roomEnded)"
        )

        // Verify the same WatchPartyRelayClient instance remains reusable after endRoom()/disconnect()
        // (guards against URLSession.invalidateAndCancel() killing subsequent rooms).
        let secondSnap = try await host.createRoom(
            relayURL: relay.baseURL, displayName: "Alice2", controlMode: .shared,
            pauseOnMemberBuffering: true, media: nil
        )
        #expect(secondSnap.roomCode != hostSnap.roomCode)
        await host.endRoom()
        await guest.disconnect()
    }
}
