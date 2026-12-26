import Foundation

/// Tracks source frame cadence, runs a smooth media-clock PLL locked to the kernel master
/// clock, and decides on every DisplayLink tick whether to ingest a source frame into
/// Super Frame history and what fractional interpolation `alpha` to synthesize.
///
/// `DKSuperFrameCadence` is a pure, `Sendable` value type: it owns no Metal resources or
/// GPU state.
public struct DKSuperFrameCadence: Sendable {

    /// Cadence lock state.
    public enum State: Equatable, Sendable {
        /// No observations yet, or just reset.
        case idle
        /// Measuring source frame intervals before engaging synthesis.
        case locking
        /// Cadence is locked; `estimatedSourceDuration` is trustworthy.
        case locked
        /// Interpolation is bypassed (paused, seeking, abnormal rate, or high-FPS source).
        case bypassed
    }

    /// Result of probing future decoded frames for the next distinct-content target.
    public struct LookaheadPlan: Equatable, Sendable {
        /// PTS of the next unique-content future frame (`> currentPts`), or `nil` if
        /// the lookahead queue is empty or all peeked frames were duplicates.
        public let nextUniquePts: Double?
        /// Number of consecutive content-duplicate frames strictly between `currentPts`
        /// and `nextUniquePts`.
        public let skippedDuplicateCount: Int
        /// `true` when every peeked future frame up to the duplicate/duration cap was
        /// identical to `currentPts`, signaling a true static hold rather than motion.
        public let isStaticHold: Bool

        public init(nextUniquePts: Double?, skippedDuplicateCount: Int, isStaticHold: Bool) {
            self.nextUniquePts = nextUniquePts
            self.skippedDuplicateCount = skippedDuplicateCount
            self.isStaticHold = isStaticHold
        }
    }

    /// Exact per-tick scheduling decision returned by `step(...)`.
    public struct TickDecision: Equatable, Sendable {
        /// `true` iff this tick delivered a new decoded source frame (`pts` changed).
        public let isNewSourceFrame: Bool
        /// `true` when the renderer should ingest this source frame into Super Frame
        /// history (`currRGBA`) and dispatch optical-flow analysis.
        public let shouldIngestSourceFrame: Bool
        /// `true` when a new lookahead cross-frame span `[currentPts, lookaheadTargetPts]`
        /// begins and the renderer should ingest the `(start, end)` unique pair.
        public let shouldIngestLookaheadTarget: Bool
        /// Target future unique-frame PTS when `shouldIngestLookaheadTarget == true`.
        public let lookaheadTargetPts: Double?
        /// `true` when this newly arrived source frame is an interior duplicate already
        /// bridged by an active cross-frame span (skip re-ingest and keep gliding `alpha`).
        public let isSkippedDuplicateFrame: Bool
        /// Number of consecutive duplicate frames skipped by the active span (`0` for on-1s).
        public let activeSkippedDuplicateCount: Int
        /// Scene-cut snap threshold (`0.5` for on-1s, `1 - 0.5/(skipped+1)` for bridged spans
        /// so hard cuts after duplicate frames snap right when the new shot begins).
        public let cutSnapAlpha: Float
        /// `true` when a PTS discontinuity occurred and GPU history should be cleared
        /// before ingesting the new frame.
        public let needsHistoryReset: Bool
        /// Fractional interpolation phase in `[0, 1]` between `prevRGBA` (`0`) and
        /// `currRGBA` (`1`), or `nil` when synthesis should not run on this tick.
        public let synthesisAlpha: Float?
        /// `true` when Super Frame is active, no new frame arrived, and this tick was
        /// intentionally skipped by `.fps60` 60Hz pacing on a 120Hz ProMotion display.
        public let isPacedSkip: Bool
        /// Honest bypass reason from the cadence state machine (`nil` when active).
        public let bypassReason: DKSuperFrameBypassReason?

        public init(
            isNewSourceFrame: Bool,
            shouldIngestSourceFrame: Bool,
            shouldIngestLookaheadTarget: Bool = false,
            lookaheadTargetPts: Double? = nil,
            isSkippedDuplicateFrame: Bool = false,
            activeSkippedDuplicateCount: Int = 0,
            cutSnapAlpha: Float = 0.5,
            needsHistoryReset: Bool,
            synthesisAlpha: Float?,
            isPacedSkip: Bool,
            bypassReason: DKSuperFrameBypassReason?
        ) {
            self.isNewSourceFrame = isNewSourceFrame
            self.shouldIngestSourceFrame = shouldIngestSourceFrame
            self.shouldIngestLookaheadTarget = shouldIngestLookaheadTarget
            self.lookaheadTargetPts = lookaheadTargetPts
            self.isSkippedDuplicateFrame = isSkippedDuplicateFrame
            self.activeSkippedDuplicateCount = activeSkippedDuplicateCount
            self.cutSnapAlpha = cutSnapAlpha
            self.needsHistoryReset = needsHistoryReset
            self.synthesisAlpha = synthesisAlpha
            self.isPacedSkip = isPacedSkip
            self.bypassReason = bypassReason
        }
    }

    public private(set) var state: State = .idle

    /// Estimated per-frame duration of the *source* content in media-time seconds.
    /// `0` until enough consecutive frames have been observed to lock.
    public private(set) var estimatedSourceDuration: Double = 0

    /// Kernel `acquire_frame` early-pop lookahead window (`KernelRust/src/video.rs` pops
    /// `vq.frames[0]` once `pts - master_pts <= 0.015`). Matching this lead maps the
    /// live `[currPts - lead, currPts + pairDur - lead]` master-clock window bijectively
    /// onto `[prevPts, currPts]` (`alpha in [0, 1]`) with zero 3:2 pulldown judder.
    public var kernelPopLeadSeconds: Double = 0.015

    // MARK: - Private tracking state

    private var prevFramePts: Double?
    private var currFramePts: Double?
    private var lastPairDuration: Double = 0
    private var hasContinuousPair: Bool = false
    private var historyStale: Bool = false

    // Cross-frame lookahead span state (`[spanStartPts, spanEndPts]`).
    private var spanStartPts: Double?
    private var spanEndPts: Double?
    private var activeSkippedDuplicates: Int = 0
    private var spanStartArrivalUptime: Double?
    private var hasEverUsedLookahead: Bool = false
    private var inStaticHold: Bool = false

    private var lastSourceArrivalUptime: Double?
    private var lastTickUptime: Double?
    private var lastPacedPresentUptime: Double = 0

    private var smoothMediaPts: Double?
    private var hasSeenPositiveMasterPos: Bool = false

    private var lockingSamples: [Double] = []

    /// `true` when cadence is currently holding on a sustained static scene (`>= 5` duplicates).
    public var isInStaticHold: Bool { inStaticHold }

    /// `true` when cadence is locked (or one sample away from locking) and ready to consume
    /// a lookahead probe on the next non-interior source frame.
    public var isReadyForLookahead: Bool {
        if state == .locked || state == .bypassed { return true }
        return state == .locking && lockingSamples.count + 1 >= Self.lockingSampleCountRequired
    }

    /// `true` when `pts` falls strictly inside the currently active lookahead cross-frame
    /// span `(spanStartPts, spanEndPts)`, meaning it is an already-bridged duplicate frame
    /// and the caller can skip probing the future queue on this tick.
    public func isInteriorSkippedDuplicate(pts: Double) -> Bool {
        guard state == .locked,
              let start = spanStartPts,
              let end = spanEndPts else {
            return false
        }
        return pts > start + 1e-4 && pts < end - 1e-4
    }

    private static let lockingSampleCountRequired = 4
    private static let maxLockingSamples = 12
    private static let minSourceDuration = 1.0 / 240.0
    private static let maxSourceDuration = 1.0 / 4.0

    /// Standard cinema & broadcast frame durations used to eliminate 1ms container PTS jitter.
    private static let standardFrameDurations: [Double] = [
        1001.0 / 24_000.0, // 23.976 fps
        1.0 / 24.0,        // 24.000 fps
        1.0 / 25.0,        // 25.000 fps
        1001.0 / 30_000.0, // 29.970 fps
        1.0 / 30.0,        // 30.000 fps
        1.0 / 48.0,        // 48.000 fps
        1.0 / 50.0,        // 50.000 fps
        1001.0 / 60_000.0, // 59.940 fps
        1.0 / 60.0         // 60.000 fps
    ]

    public init(kernelPopLeadSeconds: Double = 0.015) {
        self.kernelPopLeadSeconds = kernelPopLeadSeconds
    }

    /// Resets all cadence, pair continuity, and PLL clock tracking.
    /// Call on seek, source switch, or when turning Super Frame off/changing modes.
    public mutating func reset() {
        state = .idle
        estimatedSourceDuration = 0
        prevFramePts = nil
        currFramePts = nil
        lastPairDuration = 0
        hasContinuousPair = false
        historyStale = false
        spanStartPts = nil
        spanEndPts = nil
        activeSkippedDuplicates = 0
        spanStartArrivalUptime = nil
        hasEverUsedLookahead = false
        inStaticHold = false
        lastSourceArrivalUptime = nil
        lastTickUptime = nil
        lastPacedPresentUptime = 0
        smoothMediaPts = nil
        hasSeenPositiveMasterPos = false
        lockingSamples.removeAll(keepingCapacity: true)
    }

    /// Evaluates one DisplayLink tick and returns the exact ingest/synthesis decision.
    ///
    /// Safe and intended to be called on *every* DisplayLink tick (both new source frame
    /// ticks and in-between interpolation ticks). Unlike an arrival-only observer, duplicate
    /// ticks never overwrite `lastSourceArrivalUptime` or falsely report `isNewSourceFrame`.
    public mutating func step(
        pts: Double,
        isNewFrame: Bool,
        masterPos: Double,
        uptime: Double,
        isSeeking: Bool,
        isPaused: Bool,
        playbackRate: Double,
        displayRefreshPeriod: Double,
        mode: DKSuperFrameMode,
        lookahead: LookaheadPlan? = nil,
        isDuplicateOfPrevious: Bool = false
    ) -> TickDecision {
        guard mode != .off else {
            reset()
            return TickDecision(
                isNewSourceFrame: isNewFrame,
                shouldIngestSourceFrame: false,
                needsHistoryReset: false,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .off
            )
        }

        if isSeeking {
            reset()
            return TickDecision(
                isNewSourceFrame: isNewFrame,
                shouldIngestSourceFrame: false,
                needsHistoryReset: true,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .paused
            )
        }

        if isPaused {
            state = (state == .idle) ? .idle : .bypassed
            smoothMediaPts = nil
            lastTickUptime = uptime
            clearLookaheadSpan()
            if isNewFrame { historyStale = true; hasContinuousPair = false }
            return TickDecision(
                isNewSourceFrame: isNewFrame,
                shouldIngestSourceFrame: false,
                needsHistoryReset: false,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .paused
            )
        }

        guard playbackRate >= 0.5, playbackRate <= 2.0 else {
            state = .bypassed
            smoothMediaPts = nil
            lastTickUptime = uptime
            clearLookaheadSpan()
            if isNewFrame { historyStale = true; hasContinuousPair = false }
            return TickDecision(
                isNewSourceFrame: isNewFrame,
                shouldIngestSourceFrame: false,
                needsHistoryReset: false,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .rateOutOfRange
            )
        }

        // Advance smooth media-clock PLL locked to kernel master clock.
        updateSmoothMediaClock(masterPos: masterPos, uptime: uptime, playbackRate: playbackRate)
        lastTickUptime = uptime

        var needsHistoryReset = false
        let genuinelyNewFrame: Bool
        if let curr = currFramePts {
            genuinelyNewFrame = isNewFrame || abs(pts - curr) > 1e-5
        } else {
            genuinelyNewFrame = true
        }

        if genuinelyNewFrame {
            if let prev = currFramePts {
                let delta = pts - prev
                if delta > Self.minSourceDuration && delta < Self.maxSourceDuration {
                    prevFramePts = prev
                    currFramePts = pts
                    lastPairDuration = delta
                    hasContinuousPair = true
                    recordValidInterval(delta)
                } else if abs(delta) > 1e-5 {
                    // Backward jump, loop, or large drop: break pair continuity cleanly.
                    prevFramePts = nil
                    currFramePts = pts
                    lastPairDuration = 0
                    hasContinuousPair = false
                    clearLookaheadSpan()
                    inStaticHold = false
                    needsHistoryReset = true
                    smoothMediaPts = masterPos > 0 ? masterPos : nil
                }
            } else {
                currFramePts = pts
                hasContinuousPair = false
                if state == .idle {
                    state = .locking
                }
            }
            lastSourceArrivalUptime = uptime
        }

        // High-FPS auto-bypass: if effective unique-content frame rate already approaches or
        // exceeds the effective target frame rate (60 fps for `.fps60`, or display refresh for
        // `.fps120`), bypass both optical-flow ingest and synthesis to save GPU power. A 60fps
        // container padded with duplicate frames (e.g. 24fps/12fps anime) has
        // `effectiveSpanDur > estimatedSourceDuration` and still interpolates smoothly.
        let safeRefresh = max(1.0 / 240.0, min(1.0 / 24.0, displayRefreshPeriod))
        let targetDisplayPeriod: Double = (mode == .fps60) ? max(safeRefresh, 1.0 / 60.0) : safeRefresh
        let plannedSpanDur: Double = {
            if let plan = lookahead, let target = plan.nextUniquePts, target > pts + Self.minSourceDuration {
                return target - pts
            }
            if let s = spanStartPts, let e = spanEndPts, e > s + Self.minSourceDuration {
                return e - s
            }
            return estimatedSourceDuration
        }()
        if state == .locked, estimatedSourceDuration > 0 {
            let effectiveContentDur = max(estimatedSourceDuration, plannedSpanDur) / playbackRate
            if effectiveContentDur <= targetDisplayPeriod * 1.15 {
                state = .bypassed
                clearLookaheadSpan()
                if genuinelyNewFrame { historyStale = true; hasContinuousPair = false }
                return TickDecision(
                    isNewSourceFrame: genuinelyNewFrame,
                    shouldIngestSourceFrame: false,
                    needsHistoryReset: needsHistoryReset,
                    synthesisAlpha: nil,
                    isPacedSkip: false,
                    bypassReason: .highSourceFPS
                )
            }
        } else if state == .bypassed, estimatedSourceDuration > 0 {
            let effectiveContentDur = max(estimatedSourceDuration, plannedSpanDur) / playbackRate
            if effectiveContentDur <= targetDisplayPeriod * 1.15 {
                clearLookaheadSpan()
                if genuinelyNewFrame { historyStale = true; hasContinuousPair = false }
                return TickDecision(
                    isNewSourceFrame: genuinelyNewFrame,
                    shouldIngestSourceFrame: false,
                    needsHistoryReset: needsHistoryReset,
                    synthesisAlpha: nil,
                    isPacedSkip: false,
                    bypassReason: .highSourceFPS
                )
            }
            // Resumed from pause/rate/high-FPS bypass with valid cadence estimate.
            state = .locked
        }

        if historyStale && genuinelyNewFrame {
            needsHistoryReset = true
            hasContinuousPair = false
            clearLookaheadSpan()
            inStaticHold = false
            historyStale = false
        }

        // While locking, still ingest frames into GPU history so `hasValidPair` is already
        // true the instant cadence locks (zero extra warmup lag).
        if state != .locked {
            return TickDecision(
                isNewSourceFrame: genuinelyNewFrame,
                shouldIngestSourceFrame: genuinelyNewFrame,
                needsHistoryReset: needsHistoryReset,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .lockingCadence
            )
        }

        // MARK: Lookahead Cross-Frame Interpolation Path
        if genuinelyNewFrame,
           let s = spanStartPts,
           let e = spanEndPts,
           pts > s + 1e-4,
           pts < e - 1e-4 {
            // Interior skipped duplicate frame (e.g. A1 inside [A0 -> B0]): do NOT overwrite
            // GPU history or re-run optical flow; continue gliding smoothly along [s, e].
            let alpha = computeLookaheadAlpha(startPts: s, endPts: e, uptime: uptime, playbackRate: playbackRate)
            lastPacedPresentUptime = uptime
            return TickDecision(
                isNewSourceFrame: true,
                shouldIngestSourceFrame: false,
                shouldIngestLookaheadTarget: false,
                lookaheadTargetPts: nil,
                isSkippedDuplicateFrame: true,
                activeSkippedDuplicateCount: activeSkippedDuplicates,
                cutSnapAlpha: Self.cutSnapAlpha(forSkipped: activeSkippedDuplicates),
                needsHistoryReset: false,
                synthesisAlpha: alpha,
                isPacedSkip: false,
                bypassReason: nil
            )
        }

        if genuinelyNewFrame, let plan = lookahead {
            if inStaticHold {
                if !isDuplicateOfPrevious {
                    inStaticHold = false
                } else if !plan.isStaticHold && plan.skippedDuplicateCount == 0 && plan.nextUniquePts != nil {
                    // Final frame of a sustained static hold immediately before the next
                    // unique drawing: exit hold and interpolate the single transition step.
                    inStaticHold = false
                } else {
                    clearLookaheadSpan()
                    return TickDecision(
                        isNewSourceFrame: true,
                        shouldIngestSourceFrame: false,
                        needsHistoryReset: needsHistoryReset,
                        synthesisAlpha: nil,
                        isPacedSkip: false,
                        bypassReason: nil
                    )
                }
            }

            if plan.isStaticHold {
                inStaticHold = true
                clearLookaheadSpan()
                return TickDecision(
                    isNewSourceFrame: true,
                    shouldIngestSourceFrame: false,
                    needsHistoryReset: needsHistoryReset,
                    synthesisAlpha: nil,
                    isPacedSkip: false,
                    bypassReason: nil
                )
            }

            if let targetPts = plan.nextUniquePts, targetPts > pts + Self.minSourceDuration {
                spanStartPts = pts
                spanEndPts = targetPts
                activeSkippedDuplicates = max(0, plan.skippedDuplicateCount)
                spanStartArrivalUptime = uptime
                hasEverUsedLookahead = true
                let alpha = computeLookaheadAlpha(startPts: pts, endPts: targetPts, uptime: uptime, playbackRate: playbackRate)
                lastPacedPresentUptime = uptime
                return TickDecision(
                    isNewSourceFrame: true,
                    shouldIngestSourceFrame: true,
                    shouldIngestLookaheadTarget: true,
                    lookaheadTargetPts: targetPts,
                    isSkippedDuplicateFrame: false,
                    activeSkippedDuplicateCount: activeSkippedDuplicates,
                    cutSnapAlpha: Self.cutSnapAlpha(forSkipped: activeSkippedDuplicates),
                    needsHistoryReset: needsHistoryReset,
                    synthesisAlpha: alpha,
                    isPacedSkip: false,
                    bypassReason: nil
                )
            }

            // Lookahead queue momentarily empty (e.g. EOF or transient starvation).
            clearLookaheadSpan()
            if hasEverUsedLookahead {
                // Never jump backward in time from lookahead mode to causal `[prev, curr]`.
                return TickDecision(
                    isNewSourceFrame: true,
                    shouldIngestSourceFrame: false,
                    needsHistoryReset: needsHistoryReset,
                    synthesisAlpha: nil,
                    isPacedSkip: false,
                    bypassReason: .buildingHistory
                )
            }
        }

        if !genuinelyNewFrame, let s = spanStartPts, let e = spanEndPts {
            if mode == .fps60 && safeRefresh < (1.0 / 85.0) {
                if lastPacedPresentUptime > 0 && (uptime - lastPacedPresentUptime) < (1.0 / 68.0) {
                    return TickDecision(
                        isNewSourceFrame: false,
                        shouldIngestSourceFrame: false,
                        activeSkippedDuplicateCount: activeSkippedDuplicates,
                        cutSnapAlpha: Self.cutSnapAlpha(forSkipped: activeSkippedDuplicates),
                        needsHistoryReset: false,
                        synthesisAlpha: nil,
                        isPacedSkip: true,
                        bypassReason: nil
                    )
                }
            }
            let alpha = computeLookaheadAlpha(startPts: s, endPts: e, uptime: uptime, playbackRate: playbackRate)
            lastPacedPresentUptime = uptime
            return TickDecision(
                isNewSourceFrame: false,
                shouldIngestSourceFrame: false,
                activeSkippedDuplicateCount: activeSkippedDuplicates,
                cutSnapAlpha: Self.cutSnapAlpha(forSkipped: activeSkippedDuplicates),
                needsHistoryReset: false,
                synthesisAlpha: alpha,
                isPacedSkip: false,
                bypassReason: nil
            )
        }

        if inStaticHold || hasEverUsedLookahead {
            return TickDecision(
                isNewSourceFrame: genuinelyNewFrame,
                shouldIngestSourceFrame: false,
                needsHistoryReset: needsHistoryReset,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: inStaticHold ? nil : .buildingHistory
            )
        }

        guard hasContinuousPair, let prevP = prevFramePts, let currP = currFramePts else {
            return TickDecision(
                isNewSourceFrame: genuinelyNewFrame,
                shouldIngestSourceFrame: genuinelyNewFrame,
                needsHistoryReset: needsHistoryReset,
                synthesisAlpha: nil,
                isPacedSkip: false,
                bypassReason: .buildingHistory
            )
        }

        // `.fps60` mode targets smooth ~60Hz output on 120Hz ProMotion panels
        // (presenting every other in-between tick), while `.fps120` targets the
        // full display refresh rate (up to 120Hz).
        if !genuinelyNewFrame && mode == .fps60 && safeRefresh < (1.0 / 85.0) {
            if lastPacedPresentUptime > 0 && (uptime - lastPacedPresentUptime) < (1.0 / 68.0) {
                return TickDecision(
                    isNewSourceFrame: false,
                    shouldIngestSourceFrame: false,
                    needsHistoryReset: false,
                    synthesisAlpha: nil,
                    isPacedSkip: true,
                    bypassReason: nil
                )
            }
        }

        let alpha = computeAlpha(
            prevPts: prevP,
            currPts: currP,
            uptime: uptime,
            playbackRate: playbackRate
        )
        lastPacedPresentUptime = uptime

        return TickDecision(
            isNewSourceFrame: genuinelyNewFrame,
            shouldIngestSourceFrame: genuinelyNewFrame,
            needsHistoryReset: needsHistoryReset,
            synthesisAlpha: alpha,
            isPacedSkip: false,
            bypassReason: nil
        )
    }

    // MARK: - Private helpers

    private mutating func recordValidInterval(_ delta: Double) {
        switch state {
        case .idle:
            state = .locking
            lockingSamples.removeAll(keepingCapacity: true)
            lockingSamples.append(delta)

        case .bypassed:
            if estimatedSourceDuration > 0 {
                let blended = estimatedSourceDuration * 0.92 + delta * 0.08
                estimatedSourceDuration = Self.snapToStandardDuration(blended, tolerance: 0.015)
            } else {
                state = .locking
                lockingSamples.removeAll(keepingCapacity: true)
                lockingSamples.append(delta)
            }

        case .locking:
            lockingSamples.append(delta)
            if lockingSamples.count > Self.maxLockingSamples {
                lockingSamples.removeFirst(lockingSamples.count - Self.maxLockingSamples)
            }
            if lockingSamples.count >= Self.lockingSampleCountRequired {
                let sorted = lockingSamples.sorted()
                let median = sorted[sorted.count / 2]
                estimatedSourceDuration = Self.snapToStandardDuration(median, tolerance: 0.02)
                state = .locked
            }

        case .locked:
            let blended = estimatedSourceDuration * 0.92 + delta * 0.08
            estimatedSourceDuration = Self.snapToStandardDuration(blended, tolerance: 0.015)
        }
    }

    private mutating func updateSmoothMediaClock(masterPos: Double, uptime: Double, playbackRate: Double) {
        guard masterPos > 0 else { return }
        hasSeenPositiveMasterPos = true
        guard let prevSmooth = smoothMediaPts, let prevTick = lastTickUptime else {
            smoothMediaPts = masterPos
            return
        }
        let dt = min(max(uptime - prevTick, 0.0), 0.1)
        let predicted = prevSmooth + dt * playbackRate
        let error = masterPos - predicted
        if abs(error) > 0.12 {
            smoothMediaPts = masterPos
        } else {
            let maxSlack = 0.030 * max(1.0, playbackRate)
            let nudged = predicted + error * 0.20
            smoothMediaPts = min(max(nudged, masterPos - maxSlack), masterPos + maxSlack)
        }
    }

    private func computeAlpha(
        prevPts: Double,
        currPts: Double,
        uptime: Double,
        playbackRate: Double
    ) -> Float {
        let pairDur = (lastPairDuration > Self.minSourceDuration && lastPairDuration < Self.maxSourceDuration)
            ? lastPairDuration
            : estimatedSourceDuration
        guard pairDur > 0 else { return 0.0 }

        if hasSeenPositiveMasterPos, let mediaClock = smoothMediaPts {
            let lead = min(max(0.0, kernelPopLeadSeconds), pairDur * 0.45)
            let targetDisplayPts = mediaClock - pairDur + lead
            let rawAlpha = (targetDisplayPts - prevPts) / pairDur
            return Float(min(max(rawAlpha, 0.0), 1.0))
        }

        // Fallback for audio-less streams at PTS 0 or callers without master clock.
        guard let arrival = lastSourceArrivalUptime else { return 0.0 }
        let elapsed = max(0.0, uptime - arrival)
        let effectiveWallDur = pairDur / max(0.5, playbackRate)
        let rawAlpha = elapsed / max(effectiveWallDur, 1e-4)
        return Float(min(max(rawAlpha, 0.0), 1.0))
    }

    private mutating func clearLookaheadSpan() {
        spanStartPts = nil
        spanEndPts = nil
        activeSkippedDuplicates = 0
        spanStartArrivalUptime = nil
    }

    private func computeLookaheadAlpha(
        startPts: Double,
        endPts: Double,
        uptime: Double,
        playbackRate: Double
    ) -> Float {
        let spanDur = endPts - startPts
        guard spanDur > 1e-6 else { return 0.0 }

        if hasSeenPositiveMasterPos, let mediaClock = smoothMediaPts {
            let lead = min(max(0.0, kernelPopLeadSeconds), spanDur * 0.45)
            let targetDisplayPts = mediaClock + lead
            let rawAlpha = (targetDisplayPts - startPts) / spanDur
            return Float(min(max(rawAlpha, 0.0), 1.0))
        }

        guard let arrival = spanStartArrivalUptime else { return 0.0 }
        let elapsed = max(0.0, uptime - arrival)
        let effectiveWallDur = spanDur / max(0.5, playbackRate)
        let rawAlpha = elapsed / max(effectiveWallDur, 1e-4)
        return Float(min(max(rawAlpha, 0.0), 1.0))
    }

    private static func cutSnapAlpha(forSkipped skipped: Int) -> Float {
        let frames = max(1, skipped + 1)
        return 1.0 - (0.5 / Float(frames))
    }

    private static func snapToStandardDuration(_ raw: Double, tolerance: Double) -> Double {
        for candidate in standardFrameDurations {
            if abs(raw - candidate) / candidate <= tolerance {
                return candidate
            }
        }
        return raw
    }
}
