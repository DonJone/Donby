import Foundation
import Testing
@testable import DonbyCore

@Suite("WatchParty Sync Engine Tests")
struct WatchPartySyncEngineTests {
    @Test func personalOffsetClamping() {
        var engine = WatchPartySyncEngine()
        engine.setPersonalOffset(50.0)
        #expect(engine.personalOffsetSeconds == engine.config.maxPersonalOffsetSeconds)

        engine.setPersonalOffset(-99.0)
        #expect(engine.personalOffsetSeconds == -engine.config.maxPersonalOffsetSeconds)

        engine.setPersonalOffset(2.5)
        #expect(engine.personalOffsetSeconds == 2.5)
    }

    @Test func explicitSeekAppliesImmediatelyWithPersonalOffset() {
        var engine = WatchPartySyncEngine()
        engine.setPersonalOffset(-1.5)

        let actions = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.05,
            localIsPlaying: false,
            localIsBuffering: false,
            targetPosition: 50.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: true,
            nowMs: 1000
        )

        #expect(actions.playStateChange == true)
        #expect(actions.seekTarget == 48.5)
        #expect(actions.targetRate == 1.0)
        #expect(!engine.isCatchingUp)
    }

    @Test func pausedTargetSeeksOnlyBeyondThreshold() {
        var engine = WatchPartySyncEngine()

        let smallDrift = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: false,
            localIsBuffering: false,
            targetPosition: 20.10,
            targetRate: 1.0,
            targetIsPlaying: false,
            explicitSeek: false,
            nowMs: 1000
        )
        #expect(smallDrift.isEmpty)

        let largeDrift = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 20.5,
            targetRate: 1.0,
            targetIsPlaying: false,
            explicitSeek: false,
            nowMs: 2000
        )
        #expect(largeDrift.playStateChange == false)
        #expect(largeDrift.seekTarget == 20.5)
    }

    @Test func bufferingSuppressesDriftCorrection() {
        var engine = WatchPartySyncEngine()
        let actions = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: true,
            targetPosition: 15.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1000
        )
        #expect(actions.seekTarget == nil)
        #expect(actions.targetRate == nil)
    }

    @Test func sustainedModerateDriftEngagesProportionalRateControllerThenConverges() {
        var engine = WatchPartySyncEngine()

        // Prime the engine's epoch/baseline tracking (legacy wrapper treats the very first call
        // as an initial sync) so subsequent assertions exercise steady-state drift handling.
        _ = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: true,
            nowMs: 0
        )

        // Drift (+0.6s) is above deadband (0.25s) but below hardSeekThreshold (2.0s): the v2
        // engine must sustain it for driftSustainMs (450ms) before nudging rate — no immediate
        // action on the very first sample.
        let first = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1000
        )
        #expect(first.seekTarget == nil)
        #expect(!engine.isCatchingUp)

        // After the sustain window elapses with drift still present, the engine engages a
        // proportional rate nudge (no hard seek, since we're below hardSeekThreshold).
        let sustained = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1600
        )
        #expect(sustained.seekTarget == nil)
        #expect(sustained.targetRate != nil)
        #expect((sustained.targetRate ?? 0) > 1.0)
        #expect(engine.isCatchingUp)

        // Once local position catches up and stays caught up across further samples, the
        // smoothed (EMA) drift decays below the release deadband (0.14s), catch-up stops, and
        // rate is restored to the remote rate.
        _ = engine.reconcile(
            localPosition: 10.6,
            localRate: sustained.targetRate ?? 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2200
        )
        let converged = engine.reconcile(
            localPosition: 10.6,
            localRate: 1.0586,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2800
        )
        #expect(!engine.isCatchingUp)
        #expect(converged.targetRate == 1.0)
    }

    @Test func hardDriftSeeksImmediatelyAndRespectsCooldown() {
        var engine = WatchPartySyncEngine()

        // Prime the engine's epoch/baseline tracking (legacy wrapper treats the very first call
        // as an initial sync) so subsequent assertions exercise steady-state drift handling.
        _ = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 20.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: true,
            nowMs: 0
        )

        // Drift of +3.0s is at/above hardSeekThresholdSeconds (2.0s): first sample starts the
        // sustain window, second sample (after driftSustainMs) triggers an immediate seek.
        _ = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 23.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1000
        )
        let hardSeek = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 23.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1600
        )
        #expect(hardSeek.seekTarget == 23.0)
        #expect(hardSeek.targetRate == nil)

        // Within seekCooldownSeconds (2.0s) of the last seek, another large, sustained drift is
        // suppressed even though it clears the sustain window.
        _ = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 25.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2200
        )
        let cooledBlocked = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 25.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2800
        )
        #expect(cooledBlocked.seekTarget == nil)

        // After the cooldown fully elapses (>= 2.0s since the 1600ms seek) and the drift has
        // stayed sustained, the next sample is allowed to seek again.
        let cooledAllowed = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 25.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 3700
        )
        #expect(cooledAllowed.seekTarget == 25.0)
    }

    @Test func authorityArbitrationAndEpochDeduplication() {
        var engine = WatchPartySyncEngine()

        // Host always accepts
        #expect(engine.shouldAcceptRemoteUpdate(
            incomingTimestampMs: 100,
            localLastMutationMs: 5000,
            isHost: true,
            controlMode: .shared
        ))

        // hostOnly always accepts remote updates on member
        #expect(engine.shouldAcceptRemoteUpdate(
            incomingTimestampMs: 100,
            localLastMutationMs: 5000,
            isHost: false,
            controlMode: .hostOnly
        ))

        // Shared mode respects authorityArbitrationWindowMs (1200ms)
        #expect(engine.shouldAcceptRemoteUpdate(
            incomingTimestampMs: 4000,
            localLastMutationMs: 5000,
            isHost: false,
            controlMode: .shared
        ))
        #expect(!engine.shouldAcceptRemoteUpdate(
            incomingTimestampMs: 3500,
            localLastMutationMs: 5000,
            isHost: false,
            controlMode: .shared
        ))

        // Epoch monotonicity
        let firstEpoch = engine.consumeEpochIfNew(1)
        let dupEpoch = engine.consumeEpochIfNew(1)
        let lowerEpoch = engine.consumeEpochIfNew(0)
        let nextEpoch = engine.consumeEpochIfNew(2)
        #expect(firstEpoch)
        #expect(!dupEpoch)
        #expect(!lowerEpoch)
        #expect(nextEpoch)

        engine.setPersonalOffset(3.0)
        engine.reset()
        #expect(engine.personalOffsetSeconds == 0)
        #expect(engine.lastHandledEpoch == nil)
        #expect(!engine.isCatchingUp)
    }
}
