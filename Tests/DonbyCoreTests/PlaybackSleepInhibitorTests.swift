import Foundation
import Testing
@testable import DonbyCore

private final class MockDisplaySleepBackend: DisplaySleepAssertionBackend {
    var acquireReasons: [String] = []
    var releaseCount: Int = 0
    var activeGrants: Int = 0

    func acquire(reason: String) -> DisplaySleepAssertionGrant? {
        acquireReasons.append(reason)
        activeGrants += 1
        return DisplaySleepAssertionGrant(hasIOPMAssertion: true, hasProcessActivity: true)
    }

    func release(_ grant: DisplaySleepAssertionGrant) {
        releaseCount += 1
        activeGrants -= 1
    }
}

@Suite(.serialized)
struct PlaybackSleepInhibitorTests {

    @Test func displaySleepPolicyCoversAllPlaybackStates() {
        // Active playback inhibits display sleep and screen saver
        #expect(PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: true,
            isOpeningMedia: false,
            isSwitchingEpisode: false,
            didHandlePlaybackEnded: false,
            hasError: false
        ))

        // Paused playback releases inhibition so system can sleep normally
        #expect(!PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: false,
            isOpeningMedia: false,
            isSwitchingEpisode: false,
            didHandlePlaybackEnded: false,
            hasError: false
        ))

        // Opening / reconnecting keeps inhibition continuously held
        #expect(PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: false,
            isOpeningMedia: true,
            isSwitchingEpisode: false,
            didHandlePlaybackEnded: false,
            hasError: false
        ))

        // Auto-next episode switch after previous episode ends keeps zero-gap inhibition
        #expect(PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: false,
            isOpeningMedia: false,
            isSwitchingEpisode: true,
            didHandlePlaybackEnded: true,
            hasError: false
        ))

        // Playback ended without next episode releases inhibition
        #expect(!PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: false,
            isOpeningMedia: false,
            isSwitchingEpisode: false,
            didHandlePlaybackEnded: true,
            hasError: false
        ))

        // Error always releases inhibition regardless of stale flags
        #expect(!PlaybackSleepInhibitor.shouldInhibitDisplaySleep(
            isPlaying: true,
            isOpeningMedia: true,
            isSwitchingEpisode: true,
            didHandlePlaybackEnded: false,
            hasError: true
        ))
    }

    @Test func inhibitorIsIdempotentAndReleasesOnDeinit() {
        let backend = MockDisplaySleepBackend()

        do {
            let inhibitor = PlaybackSleepInhibitor(backend: backend)
            #expect(!inhibitor.isActive)
            #expect(inhibitor.setActive(false) == false)

            #expect(inhibitor.setActive(true, reason: "Play 1") == true)
            #expect(inhibitor.isActive)
            #expect(backend.acquireReasons == ["Play 1"])
            #expect(backend.activeGrants == 1)

            // Repeated activation is idempotent
            #expect(inhibitor.setActive(true, reason: "Play 1 again") == false)
            #expect(backend.acquireReasons.count == 1)

            // Pause releases once
            #expect(inhibitor.setActive(false) == true)
            #expect(!inhibitor.isActive)
            #expect(backend.releaseCount == 1)
            #expect(backend.activeGrants == 0)
            #expect(inhibitor.setActive(false) == false)
            #expect(backend.releaseCount == 1)

            // Resume acquires again and relies on deinit cleanup
            #expect(inhibitor.setActive(true, reason: "Resume") == true)
            #expect(backend.activeGrants == 1)
        }

        #expect(backend.releaseCount == 2)
        #expect(backend.activeGrants == 0)
    }

    @Test func independentSessionInhibitorsDoNotClobberEachOther() {
        let backend = MockDisplaySleepBackend()
        let oldSession = PlaybackSleepInhibitor(backend: backend)
        let newSession = PlaybackSleepInhibitor(backend: backend)

        #expect(oldSession.setActive(true, reason: "Session A") == true)
        #expect(newSession.setActive(true, reason: "Session B") == true)
        #expect(backend.activeGrants == 2)

        oldSession.release()
        #expect(!oldSession.isActive)
        #expect(newSession.isActive)
        #expect(backend.activeGrants == 1)

        newSession.release()
        #expect(backend.activeGrants == 0)
    }

    @Test func systemBackendAcquiresRealIOPMAssertionAndHandlesEdgeReasons() {
        let backend = SystemDisplaySleepAssertionBackend()
        let overlongReason = String(repeating: "A", count: 200)
        let grant = backend.acquire(reason: overlongReason)
        #expect(grant != nil)
        #expect(grant?.hasIOPMAssertion == true)
        #expect(grant?.hasProcessActivity == true)
        if let grant {
            backend.release(grant)
        }

        let blankGrant = backend.acquire(reason: "   ")
        #expect(blankGrant != nil)
        #expect(blankGrant?.hasIOPMAssertion == true)
        if let blankGrant {
            backend.release(blankGrant)
        }
    }
}
