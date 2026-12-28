import Foundation

public struct WatchPartySyncConfig: Sendable, Equatable {
    // Legacy v1 fields — retained for binary/source compatibility. The v2 engine below no
    // longer consults the tiered thresholds directly (replaced by the continuous deadband +
    // proportional controller fields), but existing call sites still get sensible defaults.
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

    // v2 continuous deadband + targetRate-scaled proportional rate controller.
    public var deadbandSeconds: Double
    public var releaseDeadbandSeconds: Double
    public var hardSeekThresholdSeconds: Double
    public var proportionalGain: Double
    public var minRateMultiplier: Double
    public var maxRateMultiplier: Double
    public var driftEmaAlpha: Double
    public var driftSustainMs: Int64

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
        softApplyDelta: Double = 0.10,
        deadbandSeconds: Double = 0.25,
        releaseDeadbandSeconds: Double = 0.14,
        hardSeekThresholdSeconds: Double = 2.0,
        proportionalGain: Double = 0.14,
        minRateMultiplier: Double = 0.85,
        maxRateMultiplier: Double = 1.25,
        driftEmaAlpha: Double = 0.45,
        driftSustainMs: Int64 = 450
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
        self.deadbandSeconds = deadbandSeconds
        self.releaseDeadbandSeconds = releaseDeadbandSeconds
        self.hardSeekThresholdSeconds = hardSeekThresholdSeconds
        self.proportionalGain = proportionalGain
        self.minRateMultiplier = minRateMultiplier
        self.maxRateMultiplier = maxRateMultiplier
        self.driftEmaAlpha = driftEmaAlpha
        self.driftSustainMs = driftSustainMs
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

/// NTP-style ping/pong clock offset estimator: EMA-smoothed `(server - local)` offset with
/// outlier RTT rejection. Pure value type, zero I/O — the caller owns the actual ping/pong
/// network exchange and feeds samples in here.
public struct WatchPartyClockOffsetEstimator: Sendable, Equatable {
    private var rttSamples: [Double] = []
    private let maxSamples: Int
    private let emaAlpha: Double

    public private(set) var clockOffsetMs: Double = 0
    public private(set) var estimatedRttMs: Double = 0
    public private(set) var sampleCount: Int = 0

    public init(maxSamples: Int = 8, emaAlpha: Double = 0.3) {
        self.maxSamples = max(1, maxSamples)
        self.emaAlpha = min(max(emaAlpha, 0), 1)
    }

    /// Records one round-trip sample. `clientSendMs`/`clientReceiveMs` are local clock
    /// timestamps around the request; `serverNowMs` is the server's clock at receipt.
    /// Rejects negative RTT, and (once >=3 samples exist) RTT outliers beyond
    /// `max(2x median, median + 120ms)`.
    public mutating func recordSample(clientSendMs: Int64, serverNowMs: Int64, clientReceiveMs: Int64) {
        let (rttTicks, rttOverflow) = clientReceiveMs.subtractingReportingOverflow(clientSendMs)
        guard !rttOverflow, rttTicks >= 0 else { return }

        let (midpointTicks, midpointOverflow) = clientSendMs.addingReportingOverflow(clientReceiveMs)
        guard !midpointOverflow else { return }

        let rtt = Double(rttTicks)
        let offset = Double(serverNowMs) - (Double(midpointTicks) / 2.0)
        guard rtt.isFinite, offset.isFinite else { return }

        if rttSamples.count >= 3 {
            let sortedRtt = rttSamples.sorted()
            let median = sortedRtt[sortedRtt.count / 2]
            let ceiling = max(2.0 * median, median + 120.0)
            guard rtt <= ceiling else { return }
        }

        rttSamples.append(rtt)
        if rttSamples.count > maxSamples {
            rttSamples.removeFirst(rttSamples.count - maxSamples)
        }

        if sampleCount == 0 {
            clockOffsetMs = offset
            estimatedRttMs = rtt
        } else {
            clockOffsetMs = emaAlpha * offset + (1 - emaAlpha) * clockOffsetMs
            estimatedRttMs = emaAlpha * rtt + (1 - emaAlpha) * estimatedRttMs
        }
        sampleCount += 1
    }

    public mutating func reset() {
        rttSamples.removeAll()
        clockOffsetMs = 0
        estimatedRttMs = 0
        sampleCount = 0
    }
}

public struct WatchPartySyncEngine: Sendable {
    public var personalOffsetSeconds: Double
    public var isCatchingUp: Bool
    public var lastHandledEpoch: Int?
    public var config: WatchPartySyncConfig

    // Legacy v1 debounce state (used only by the v1-signature `reconcile` compatibility path).
    private var driftSampleCount: Int
    private var lastSeekAppliedAtMs: Int64?

    // v2 state: monotonic timing, CAS-style epoch/update dominance, smoothed drift.
    private var lastAppliedEpoch: Int64
    private var lastAppliedRemoteUpdatedAtMs: Int64
    private var lastSeekMonotonicMs: Int64?
    private var driftStartMonotonicMs: Int64?
    private var emaDriftSeconds: Double

    public init(config: WatchPartySyncConfig = WatchPartySyncConfig()) {
        self.config = config
        self.personalOffsetSeconds = 0
        self.isCatchingUp = false
        self.lastHandledEpoch = nil
        self.driftSampleCount = 0
        self.lastSeekAppliedAtMs = nil
        self.lastAppliedEpoch = -1
        self.lastAppliedRemoteUpdatedAtMs = 0
        self.lastSeekMonotonicMs = nil
        self.driftStartMonotonicMs = nil
        self.emaDriftSeconds = 0
    }

    public mutating func setPersonalOffset(_ offset: Double) {
        let bound = config.maxPersonalOffsetSeconds
        personalOffsetSeconds = max(-bound, min(bound, offset))
    }

    // MARK: - v2 core (continuous deadband + proportional controller)

    /// Core v2 reconciliation. All timing that must survive wall-clock jumps (seek cooldown,
    /// drift-sustain window) uses `nowMonotonicMs`; only the server-position extrapolation uses
    /// the wall clock, corrected by `clockOffsetMs` from a `WatchPartyClockOffsetEstimator`.
    public mutating func reconcile(
        localPosition: Double,
        localPaused: Bool,
        localRate: Double,
        remotePosition: Double,
        remoteRate: Double,
        remoteState: WatchPartyPlaybackState,
        remoteUpdatedAtMs: Int64,
        remoteEpoch: Int64,
        localMemberId: String? = nil,
        isHost: Bool = false,
        nowMonotonicMs: Int64,
        nowWallMs: Int64,
        clockOffsetMs: Double = 0,
        estimatedRttMs: Double = 0,
        personalOffsetSeconds: Double = 0,
        forceSeek: Bool = false
    ) -> WatchPartySyncActions {
        var actions = WatchPartySyncActions()

        let previousAppliedEpoch = lastAppliedEpoch
        let isInitialSync = remoteEpoch > previousAppliedEpoch
        if remoteEpoch >= previousAppliedEpoch {
            lastAppliedEpoch = remoteEpoch
            lastAppliedRemoteUpdatedAtMs = remoteUpdatedAtMs
        }

        let remoteIsPlaying = (remoteState == .playing)
        let remoteIsBuffering = (remoteState == .buffering)

        let nowServerMs = Double(nowWallMs) + clockOffsetMs
        var targetPosition = remotePosition + personalOffsetSeconds
        if remoteIsPlaying {
            let elapsedSeconds = max(0, (nowServerMs - Double(remoteUpdatedAtMs)) / 1000.0)
            targetPosition += elapsedSeconds * remoteRate
        }

        let drift = targetPosition - localPosition
        let absDrift = abs(drift)
        actions.effectiveDriftSeconds = drift

        if localPaused == remoteIsPlaying {
            actions.playStateChange = remoteIsPlaying
        }

        let effectiveCooldownMs = Int64(max(config.seekCooldownSeconds, (estimatedRttMs / 1000.0) * 2.5) * 1000.0)
        let cooledDown = lastSeekMonotonicMs.map { nowMonotonicMs - $0 >= effectiveCooldownMs } ?? true

        if forceSeek || isInitialSync {
            emaDriftSeconds = 0
            driftStartMonotonicMs = nil
            isCatchingUp = false
            if absDrift > config.deadbandSeconds {
                actions.seekTarget = targetPosition
                lastSeekMonotonicMs = nowMonotonicMs
            }
            if abs(localRate - remoteRate) > .ulpOfOne {
                actions.targetRate = remoteRate
            }
            return actions
        }

        if !remoteIsPlaying {
            isCatchingUp = false
            emaDriftSeconds = 0
            driftStartMonotonicMs = nil
            if absDrift > config.deadbandSeconds && cooledDown {
                actions.seekTarget = targetPosition
                lastSeekMonotonicMs = nowMonotonicMs
            }
            if abs(localRate - remoteRate) > .ulpOfOne {
                actions.targetRate = remoteRate
            }
            return actions
        }

        if remoteIsBuffering {
            emaDriftSeconds = 0
            driftStartMonotonicMs = nil
            return actions
        }

        emaDriftSeconds = config.driftEmaAlpha * drift + (1 - config.driftEmaAlpha) * emaDriftSeconds
        let smoothedAbsDrift = abs(emaDriftSeconds)

        if smoothedAbsDrift <= config.releaseDeadbandSeconds {
            driftStartMonotonicMs = nil
            isCatchingUp = false
            if abs(localRate - remoteRate) > .ulpOfOne {
                actions.targetRate = remoteRate
            }
            return actions
        }

        if smoothedAbsDrift <= config.deadbandSeconds && !isCatchingUp {
            return actions
        }

        if driftStartMonotonicMs == nil {
            driftStartMonotonicMs = nowMonotonicMs
        }
        let sustainedMs = nowMonotonicMs - (driftStartMonotonicMs ?? nowMonotonicMs)

        if absDrift >= config.hardSeekThresholdSeconds {
            guard sustainedMs >= config.driftSustainMs, cooledDown else {
                return actions
            }
            actions.seekTarget = targetPosition
            lastSeekMonotonicMs = nowMonotonicMs
            isCatchingUp = false
            emaDriftSeconds = 0
            driftStartMonotonicMs = nil
            if abs(localRate - remoteRate) > .ulpOfOne {
                actions.targetRate = remoteRate
            }
            return actions
        }

        guard sustainedMs >= config.driftSustainMs else {
            return actions
        }

        isCatchingUp = true
        let correction = max(-0.15, min(0.25, emaDriftSeconds * config.proportionalGain))
        let desiredRate = remoteRate * (1.0 + correction)
        let minRate = max(0.25, remoteRate * config.minRateMultiplier)
        let maxRate = min(4.0, remoteRate * config.maxRateMultiplier)
        actions.targetRate = min(maxRate, max(minRate, desiredRate))
        return actions
    }

    /// v2 echo/CAS guard: rejects self-echo by `senderId`, then applies epoch dominance
    /// (newer epoch always wins; older always loses; ties broken by `remoteUpdatedAtMs`).
    public func shouldAcceptRemoteUpdate(
        remoteEpoch: Int64,
        remoteUpdatedAtMs: Int64,
        senderId: String?,
        localMemberId: String?,
        forceAccept: Bool = false
    ) -> Bool {
        if !forceAccept, let senderId, let localMemberId, senderId == localMemberId {
            return false
        }
        if remoteEpoch > lastAppliedEpoch {
            return true
        }
        if remoteEpoch < lastAppliedEpoch {
            return false
        }
        return remoteUpdatedAtMs >= lastAppliedRemoteUpdatedAtMs
    }

    // MARK: - v1 compatibility wrappers (forward into the v2 engine above)

    /// Legacy signature, kept so existing callers (`WatchPartySessionManager`,
    /// `UHDPlayerCompanionController`) keep compiling/working unchanged. `nowMs` is used as both
    /// the monotonic and wall-clock input (callers don't yet distinguish the two), and
    /// `targetPosition`/`targetRate` are treated as already-extrapolated (elapsed = 0 here).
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
        if localIsBuffering {
            driftSampleCount = 0
            let drift = (targetPosition + personalOffsetSeconds) - localPosition
            return WatchPartySyncActions(effectiveDriftSeconds: drift)
        }
        driftSampleCount = 0
        lastSeekAppliedAtMs = explicitSeek ? nowMs : lastSeekAppliedAtMs

        return reconcile(
            localPosition: localPosition,
            localPaused: !localIsPlaying,
            localRate: localRate,
            remotePosition: targetPosition,
            remoteRate: targetRate,
            remoteState: targetIsPlaying ? .playing : .paused,
            remoteUpdatedAtMs: nowMs,
            remoteEpoch: Int64(lastHandledEpoch ?? 0),
            isHost: false,
            nowMonotonicMs: nowMs,
            nowWallMs: nowMs,
            clockOffsetMs: 0,
            estimatedRttMs: 0,
            personalOffsetSeconds: personalOffsetSeconds,
            forceSeek: explicitSeek
        )
    }

    /// Legacy signature, kept exactly as the v1 time-window arbitration (no epoch/senderId
    /// info is available from existing call sites to translate into the v2 CAS model).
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
        lastAppliedEpoch = -1
        lastAppliedRemoteUpdatedAtMs = 0
        lastSeekMonotonicMs = nil
        driftStartMonotonicMs = nil
        emaDriftSeconds = 0
    }
}
