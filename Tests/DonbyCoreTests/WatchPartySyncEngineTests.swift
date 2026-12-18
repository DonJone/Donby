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

    @Test func multiSampleDebounceAndRateNudgeWithHysteresis() {
        var engine = WatchPartySyncEngine()

        // First sample in rate-nudge band (drift = +0.6s) is debounced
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
        #expect(first.isEmpty)
        #expect(!engine.isCatchingUp)

        // Second consecutive sample engages rate nudge (+0.05)
        let second = engine.reconcile(
            localPosition: 10.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2000
        )
        #expect(second.seekTarget == nil)
        #expect(second.targetRate != nil)
        #expect(abs((second.targetRate ?? 0) - 1.05) < 0.0001)
        #expect(engine.isCatchingUp)

        // Inside ignore band (0.2s) but still above hysteresis (0.05s): keeps nudging
        let stillCatchingUp = engine.reconcile(
            localPosition: 10.4,
            localRate: 1.05,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 3000
        )
        #expect(engine.isCatchingUp)
        #expect(abs((stillCatchingUp.targetRate ?? 0) - 1.05) < 0.0001)

        // Inside hysteresis band (0.02s): exits catchup and restores targetRate
        let converged = engine.reconcile(
            localPosition: 10.58,
            localRate: 1.05,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 10.6,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 4000
        )
        #expect(!engine.isCatchingUp)
        #expect(converged.targetRate == 1.0)
    }

    @Test func softApplyRateNudgeAndHardSeekCooldown() {
        var engine = WatchPartySyncEngine()

        // Soft-apply band: drift = -1.0s (between 0.90 and 1.20)
        _ = engine.reconcile(
            localPosition: 21.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 20.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1000
        )
        let softApply = engine.reconcile(
            localPosition: 21.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 20.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 1500
        )
        #expect(softApply.seekTarget == nil)
        #expect(abs((softApply.targetRate ?? 0) - 0.90) < 0.0001)

        // Hard seek band: drift = +3.0s (>= 1.20s) triggers seek immediately on 2nd sample
        let hardSeek = engine.reconcile(
            localPosition: 20.0,
            localRate: 0.90,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 23.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2000
        )
        #expect(hardSeek.seekTarget == 23.0)
        #expect(hardSeek.targetRate == 1.0)

        // Within seekCooldownSeconds (2000ms): another large drift after 2 samples is suppressed
        _ = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 25.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 2500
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
            nowMs: 3000
        )
        #expect(cooledBlocked.seekTarget == nil)

        // After cooldown (>= 4000ms): seek is allowed again
        let cooledAllowed = engine.reconcile(
            localPosition: 20.0,
            localRate: 1.0,
            localIsPlaying: true,
            localIsBuffering: false,
            targetPosition: 25.0,
            targetRate: 1.0,
            targetIsPlaying: true,
            explicitSeek: false,
            nowMs: 4100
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
