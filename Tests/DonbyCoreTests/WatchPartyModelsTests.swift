import Foundation
import Testing
@testable import DonbyCore

@Suite("WatchParty Models Tests", .serialized)
struct WatchPartyModelsTests {
    @Test func serverFingerprintNormalization() {
        #expect(
            WatchPartyMediaDescriptor.normalizeServerFingerprint("HTTPS://Media.Example.COM:8920/emby/Items/123?api_key=abc")
                == "https://media.example.com:8920"
        )
        #expect(
            WatchPartyMediaDescriptor.normalizeServerFingerprint("http://LOCALHOST/jellyfin")
                == "http://localhost"
        )
        #expect(WatchPartyMediaDescriptor.normalizeServerFingerprint("not-a-url") == nil)
        #expect(WatchPartyMediaDescriptor.normalizeServerFingerprint("") == nil)
    }

    @Test func providerIdsNormalization() {
        let raw: [String: String] = [
            "Tmdb": " 12345 ",
            "IMDB": "tt0133093\n",
            "Tvdb": "   ",
            "Empty": ""
        ]
        let normalized = WatchPartyMediaDescriptor.normalizedProviderIds(raw)
        #expect(normalized["tmdb"] == "12345")
        #expect(normalized["imdb"] == "tt0133093")
        #expect(normalized["tvdb"] == nil)
        #expect(normalized["empty"] == nil)
        #expect(WatchPartyMediaDescriptor.normalizedProviderIds(nil).isEmpty)
    }

    @Test func roomSnapshotPermissionsAndExtrapolation() {
        let hostSnapshot = WatchPartyRoomSnapshot(
            roomCode: "ABCD",
            inviteCode: "ABCD-1234",
            backend: .universalRelay,
            controlMode: .hostOnly,
            hostMemberId: "m-host",
            localMemberId: "m-host",
            playbackState: .playing,
            positionSeconds: 100.0,
            playbackRate: 1.5,
            playbackAgeMs: 2000
        )
        #expect(hostSnapshot.isHost)
        #expect(hostSnapshot.canControlPlayback)
        #expect(abs(hostSnapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: 4.0) - 109.0) < 0.0001)

        var memberHostOnly = hostSnapshot
        memberHostOnly.localMemberId = "m-guest"
        #expect(!memberHostOnly.isHost)
        #expect(!memberHostOnly.canControlPlayback)

        var memberShared = memberHostOnly
        memberShared.controlMode = .shared
        #expect(memberShared.canControlPlayback)

        var pausedSnapshot = hostSnapshot
        pausedSnapshot.playbackState = .paused
        #expect(pausedSnapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: 10.0) == 100.0)

        var bufferingSnapshot = hostSnapshot
        bufferingSnapshot.playbackState = .buffering
        #expect(bufferingSnapshot.extrapolatedPositionSeconds(additionalElapsedSeconds: 10.0) == 100.0)
    }

    @Test func canControlPlaybackGatesLocalEpisodeAutoAdvance() {
        // `UniversalWatchPartyCompanion.allowsLocalEpisodeAutoAdvance` and
        // `UHDPlayerCompanionController.allowsLocalEpisodeAutoAdvance` both key off of this exact
        // permission matrix to decide whether a natural episode-end may auto-advance a member's
        // local player during an active Watch Party. Lock the matrix down so a future change to
        // `canControlPlayback`'s semantics doesn't silently reopen the non-host auto-advance hijack
        // this guards against.
        func snapshot(isHost: Bool, controlMode: WatchPartyControlMode) -> WatchPartyRoomSnapshot {
            WatchPartyRoomSnapshot(
                roomCode: "ZZZZ",
                inviteCode: "ZZZZ-0000",
                backend: .universalRelay,
                controlMode: controlMode,
                hostMemberId: "m-host",
                localMemberId: isHost ? "m-host" : "m-guest"
            )
        }

        #expect(snapshot(isHost: true, controlMode: .hostOnly).canControlPlayback)
        #expect(snapshot(isHost: true, controlMode: .shared).canControlPlayback)
        #expect(!snapshot(isHost: false, controlMode: .hostOnly).canControlPlayback)
        #expect(snapshot(isHost: false, controlMode: .shared).canControlPlayback)
    }

    @Test func inviteParserSupportsURLsAndTokenDelimiters() {
        let queryInvite = WatchPartyInviteParser.parse("https://donby.app/watch?room=ab12cd&token=SecretTok9")
        #expect(queryInvite?.roomCode == "AB12CD")
        #expect(queryInvite?.joinToken == "SecretTok9")

        let altQueryInvite = WatchPartyInviteParser.parse("donby://party?code=xy99&inviteCode=tok-77")
        #expect(altQueryInvite?.roomCode == "XY99")
        #expect(altQueryInvite?.joinToken == "tok-77")

        let pathInvite = WatchPartyInviteParser.parse("https://relay.example.com/rooms/ef56/joinToken42")
        #expect(pathInvite?.roomCode == "EF56")
        #expect(pathInvite?.joinToken == "joinToken42")

        let dashInvite = WatchPartyInviteParser.parse("  ab12-tok34  ")
        #expect(dashInvite?.roomCode == "AB12")
        #expect(dashInvite?.joinToken == "tok34")

        let colonInvite = WatchPartyInviteParser.parse("cd34:tok56")
        #expect(colonInvite?.roomCode == "CD34")
        #expect(colonInvite?.joinToken == "tok56")

        let spaceInvite = WatchPartyInviteParser.parse("ef78 tok90")
        #expect(spaceInvite?.roomCode == "EF78")
        #expect(spaceInvite?.joinToken == "tok90")

        #expect(WatchPartyInviteParser.parse("") == nil)
        #expect(WatchPartyInviteParser.parse("SINGLETOKEN") == nil)
    }

    @Test func inviteParserPreservesHyphensInTokensAndSkipsTitleLines() {
        // Regression for a P0 bug: multi-word titles must never false-match before the real
        // invite line, and base64url join tokens containing '-' must never be truncated.
        let shareText = WatchPartyInviteParser.makeShareText(
            title: "Test Night Movie",
            roomCode: "ABCD12",
            joinToken: "abc-XYZ_123-def"
        )
        let roundTripped = WatchPartyInviteParser.parse(shareText)
        #expect(roundTripped?.roomCode == "ABCD12")
        #expect(roundTripped?.joinToken == "abc-XYZ_123-def")

        let colonForm = WatchPartyInviteParser.parse("ABCD12:abc-XYZ_123-def")
        #expect(colonForm?.roomCode == "ABCD12")
        #expect(colonForm?.joinToken == "abc-XYZ_123-def")

        let hyphenForm = WatchPartyInviteParser.parse("ABCD12-abc-XYZ_123-def")
        #expect(hyphenForm?.roomCode == "ABCD12")
        #expect(hyphenForm?.joinToken == "abc-XYZ_123-def")
    }

    @Test func roomSnapshotCodableRoundTrip() throws {
        let media = WatchPartyMediaDescriptor(
            serverFingerprint: "https://media.example.com",
            itemId: "item-42",
            providerIds: ["tmdb": "603"],
            seriesName: "Sample Show",
            seasonNumber: 1,
            episodeNumber: 2,
            title: "Pilot",
            runtimeTicks: 24_000_000_000,
            localFilename: "pilot.mkv"
        )
        let member = WatchPartyMember(
            id: "m-1",
            displayName: "Host",
            role: .host,
            isBuffering: false,
            positionSeconds: 45.5,
            driftMs: 12,
            isConnected: true
        )
        let chat = WatchPartyChatMessage(
            id: "c-1",
            senderId: "m-1",
            senderName: "Host",
            text: "Ready?",
            timestampMs: 1_700_000_000_000
        )
        let snapshot = WatchPartyRoomSnapshot(
            roomCode: "RM01",
            inviteCode: "RM01-TK01",
            backend: .universalRelay,
            controlMode: .shared,
            isLocked: true,
            hostMemberId: "m-1",
            localMemberId: "m-1",
            epoch: 3,
            media: media,
            playbackState: .playing,
            positionSeconds: 45.5,
            playbackRate: 1.0,
            playbackAgeMs: 120,
            pauseOnMemberBuffering: true,
            members: [member],
            recentChat: [chat]
        )

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WatchPartyRoomSnapshot.self, from: data)
        #expect(decoded == snapshot)
    }

    @Test func settingsEffectiveRelayFallbackAndRestore() {
        let prevRelay = WatchPartySettings.customRelayURL
        let prevName = WatchPartySettings.displayName
        let prevMode = WatchPartySettings.defaultControlMode
        let prevPause = WatchPartySettings.pauseOnBuffering
        defer {
            WatchPartySettings.customRelayURL = prevRelay
            WatchPartySettings.displayName = prevName
            WatchPartySettings.defaultControlMode = prevMode
            WatchPartySettings.pauseOnBuffering = prevPause
        }

        WatchPartySettings.customRelayURL = nil
        #expect(WatchPartySettings.effectiveRelayURL == WatchPartySettings.defaultRelayURL)

        WatchPartySettings.customRelayURL = ""
        #expect(WatchPartySettings.effectiveRelayURL == WatchPartySettings.defaultRelayURL)

        WatchPartySettings.customRelayURL = "https://custom-relay.example.com"
        #expect(WatchPartySettings.effectiveRelayURL == "https://custom-relay.example.com")

        WatchPartySettings.defaultControlMode = .hostOnly
        #expect(WatchPartySettings.defaultControlMode == .hostOnly)

        WatchPartySettings.pauseOnBuffering = false
        #expect(WatchPartySettings.pauseOnBuffering == false)
    }

    @Test func preferJellyfinSyncPlayDefaultsFalseAndRoundTrips() {
        let prevPreferJellyfin = WatchPartySettings.preferJellyfinSyncPlay
        defer {
            WatchPartySettings.preferJellyfinSyncPlay = prevPreferJellyfin
        }

        UserDefaults.standard.removeObject(forKey: WatchPartySettings.preferJellyfinSyncPlayKey)
        #expect(WatchPartySettings.preferJellyfinSyncPlay == false)

        WatchPartySettings.preferJellyfinSyncPlay = true
        #expect(WatchPartySettings.preferJellyfinSyncPlay == true)

        WatchPartySettings.preferJellyfinSyncPlay = false
        #expect(WatchPartySettings.preferJellyfinSyncPlay == false)
    }

    @Test func looksLikeLegacyUHDCodeDetectsOnlyUnparsableEightCharCodes() {
        #expect(WatchPartyInviteParser.looksLikeLegacyUHDCode("AB12CD34"))
        #expect(WatchPartyInviteParser.looksLikeLegacyUHDCode("  ab12cd34  "))
        #expect(!WatchPartyInviteParser.looksLikeLegacyUHDCode("AB12CD"))
        #expect(!WatchPartyInviteParser.looksLikeLegacyUHDCode("AB12CD345"))
        #expect(!WatchPartyInviteParser.looksLikeLegacyUHDCode("cd34:tok56"))
        #expect(!WatchPartyInviteParser.looksLikeLegacyUHDCode("ab12-tok34"))
        #expect(!WatchPartyInviteParser.looksLikeLegacyUHDCode(""))
    }

    @Test func errorFormatterMapsURLErrorsAndRelayCodesToLocalizedStrings() {
        let timeout = WatchPartyErrorFormatter.localizedMessage(for: URLError(.timedOut))
        #expect(!timeout.isEmpty)

        let unreachable = WatchPartyErrorFormatter.localizedMessage(for: URLError(.notConnectedToInternet))
        #expect(!unreachable.isEmpty)
        let unreachable2 = WatchPartyErrorFormatter.localizedMessage(for: URLError(.cannotConnectToHost))
        #expect(unreachable2 == unreachable)

        struct RelayLikeError: Error, CustomStringConvertible {
            let description: String
        }

        let notFound = WatchPartyErrorFormatter.localizedMessage(for: RelayLikeError(description: "room_not_found"))
        #expect(!notFound.isEmpty)
        let lockedOrFull = WatchPartyErrorFormatter.localizedMessage(for: RelayLikeError(description: "room_locked"))
        #expect(!lockedOrFull.isEmpty)
        let ended = WatchPartyErrorFormatter.localizedMessage(for: RelayLikeError(description: "room_ended (410)"))
        #expect(!ended.isEmpty)
        let kicked = WatchPartyErrorFormatter.localizedMessage(for: RelayLikeError(description: "kicked by host"))
        #expect(!kicked.isEmpty)

        struct OpaqueError: Error {}
        let fallback = WatchPartyErrorFormatter.localizedMessage(for: OpaqueError())
        #expect(fallback == OpaqueError().localizedDescription)
    }
}
