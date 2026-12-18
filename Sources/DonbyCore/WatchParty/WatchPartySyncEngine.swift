import Foundation

public struct WatchPartySyncConfig: Sendable, Equatable {
    public var ignoreThresholdSeconds: Double
    public var rateNudgeThresholdSeconds: Double
    public var softApplyThresholdSeconds: Double
    public var pausedSeekThresholdSeconds: Double
    public var catchupHysteresisSeconds: Double
    public var seekCooldownSeconds: Double
    public var authorityArbitrationWindowMs: Int64
    public var requiredDriftSamples: Int
    public var maxPersonalOffsetSeconds: Double
    public var rateNudgeDelta: Double
    public var softApplyDelta: Double

    public init(
        ignoreThresholdSeconds: Double = 0.45,
        rateNudgeThresholdSeconds: Double = 0.90,
        softApplyThresholdSeconds: Double = 1.20,
        pausedSeekThresholdSeconds: Double = 0.15,
        catchupHysteresisSeconds: Double = 0.05,
        seekCooldownSeconds: Double = 2.0,
        authorityArbitrationWindowMs: Int64 = 1200,
        requiredDriftSamples: Int = 2,
        maxPersonalOffsetSeconds: Double = 30.0,
        rateNudgeDelta: Double = 0.05,
        softApplyDelta: Double = 0.10
    ) {
        self.ignoreThresholdSeconds = ignoreThresholdSeconds
        self.rateNudgeThresholdSeconds = rateNudgeThresholdSeconds
        self.softApplyThresholdSeconds = softApplyThresholdSeconds
        self.pausedSeekThresholdSeconds = pausedSeekThresholdSeconds
        self.catchupHysteresisSeconds = catchupHysteresisSeconds
        self.seekCooldownSeconds = seekCooldownSeconds
        self.authorityArbitrationWindowMs = authorityArbitrationWindowMs
        self.requiredDriftSamples = requiredDriftSamples
        self.maxPersonalOffsetSeconds = maxPersonalOffsetSeconds
        self.rateNudgeDelta = rateNudgeDelta
        self.softApplyDelta = softApplyDelta
    }

    public static let standard = WatchPartySyncConfig()
}

public struct WatchPartySyncActions: Sendable, Equatable {
    public var playStateChange: Bool?
    public var targetRate: Double?
    public var seekTarget: Double?
    public var effectiveDriftSeconds: Double

    public init(
        playStateChange: Bool? = nil,
        targetRate: Double? = nil,
        seekTarget: Double? = nil,
        effectiveDriftSeconds: Double = 0
    ) {
        self.playStateChange = playStateChange
        self.targetRate = targetRate
        self.seekTarget = seekTarget
        self.effectiveDriftSeconds = effectiveDriftSeconds
    }

    public var isEmpty: Bool {
        playStateChange == nil && targetRate == nil && seekTarget == nil
    }
}

public struct WatchPartySyncEngine: Sendable {
    public var personalOffsetSeconds: Double
    public var isCatchingUp: Bool
    public var lastHandledEpoch: Int?
    public var config: WatchPartySyncConfig

    private var driftSampleCount: Int
    private var lastSeekAppliedAtMs: Int64?

    public init(config: WatchPartySyncConfig = WatchPartySyncConfig()) {
        self.config = config
        self.personalOffsetSeconds = 0
        self.isCatchingUp = false
        self.lastHandledEpoch = nil
        self.driftSampleCount = 0
        self.lastSeekAppliedAtMs = nil
    }

    public mutating func setPersonalOffset(_ offset: Double) {
        let bound = config.maxPersonalOffsetSeconds
        personalOffsetSeconds = max(-bound, min(bound, offset))
    }

    public mutating func reconcile(
        localPosition: Double,
        localRate: Double,
        localIsPlaying: Bool,
        localIsBuffering: Bool,
        targetPosition: Double,
        targetRate: Double,
        targetIsPlaying: Bool,
        explicitSeek: Bool,
        nowMs: Int64
    ) -> WatchPartySyncActions {
        var actions = WatchPartySyncActions()

        let adjustedTarget = targetPosition + personalOffsetSeconds
        let drift = adjustedTarget - localPosition
        let absDrift = abs(drift)
        actions.effectiveDriftSeconds = drift

        if localIsPlaying != targetIsPlaying {
            actions.playStateChange = targetIsPlaying
        }

        if explicitSeek {
            actions.seekTarget = adjustedTarget
            isCatchingUp = false
            driftSampleCount = 0
            lastSeekAppliedAtMs = nowMs
            if abs(localRate - targetRate) > .ulpOfOne {
                actions.targetRate = targetRate
            }
            return actions
        }

        if !targetIsPlaying {
            if absDrift > config.pausedSeekThresholdSeconds {
                actions.seekTarget = adjustedTarget
                lastSeekAppliedAtMs = nowMs
            }
            isCatchingUp = false
            driftSampleCount = 0
            if abs(localRate - targetRate) > .ulpOfOne {
                actions.targetRate = targetRate
            }
            return actions
        }

        if localIsBuffering {
            driftSampleCount = 0
            return actions
        }

        if absDrift <= config.ignoreThresholdSeconds {
            driftSampleCount = 0
            if isCatchingUp {
                if absDrift <= config.catchupHysteresisSeconds {
                    isCatchingUp = false
                    if abs(localRate - targetRate) > .ulpOfOne {
                        actions.targetRate = targetRate
                    }
                } else {
                    let nudge = drift > 0 ? config.rateNudgeDelta : -config.rateNudgeDelta
                    actions.targetRate = max(0.1, targetRate + nudge)
                }
            } else if abs(localRate - targetRate) > .ulpOfOne {
                actions.targetRate = targetRate
            }
            return actions
        }

        driftSampleCount += 1
        guard driftSampleCount >= config.requiredDriftSamples else {
            return actions
        }

        if absDrift >= config.softApplyThresholdSeconds {
            let cooldownMs = Int64(config.seekCooldownSeconds * 1000)
            let cooledDown = lastSeekAppliedAtMs.map { nowMs - $0 >= cooldownMs } ?? true
            if cooledDown {
                actions.seekTarget = adjustedTarget
                lastSeekAppliedAtMs = nowMs
                isCatchingUp = false
                driftSampleCount = 0
                if abs(localRate - targetRate) > .ulpOfOne {
                    actions.targetRate = targetRate
                }
            }
            return actions
        }

        isCatchingUp = true
        if absDrift >= config.rateNudgeThresholdSeconds {
            let nudge = drift > 0 ? config.softApplyDelta : -config.softApplyDelta
            actions.targetRate = max(0.1, targetRate + nudge)
        } else {
            let nudge = drift > 0 ? config.rateNudgeDelta : -config.rateNudgeDelta
            actions.targetRate = max(0.1, targetRate + nudge)
        }

        return actions
    }

    public func shouldAcceptRemoteUpdate(
        incomingTimestampMs: Int64,
        localLastMutationMs: Int64?,
        isHost: Bool,
        controlMode: WatchPartyControlMode
    ) -> Bool {
        if isHost {
            return true
        }
        switch controlMode {
        case .shared:
            guard let localLastMutationMs else { return true }
            let delta = incomingTimestampMs - localLastMutationMs
            return delta >= -config.authorityArbitrationWindowMs
        case .hostOnly:
            return true
        }
    }

    public mutating func consumeEpochIfNew(_ epoch: Int) -> Bool {
        if let lastHandledEpoch, epoch <= lastHandledEpoch {
            return false
        }
        lastHandledEpoch = epoch
        isCatchingUp = false
        driftSampleCount = 0
        return true
    }

    public mutating func reset() {
        personalOffsetSeconds = 0
        isCatchingUp = false
        lastHandledEpoch = nil
        driftSampleCount = 0
        lastSeekAppliedAtMs = nil
    }
}
