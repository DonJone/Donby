import CoreVideo
import Foundation
import Metal
import Testing
import DonbyKernelC
@testable import DonbyMetalRenderer

@Suite("Super Frame Content Duplicate Detection & Cross-Frame Interpolation")
struct SuperFrameDuplicateInterpolationTests {

    // MARK: - Test PixelBuffer Builders

    private func makeNV12Buffer(
        width: Int = 640,
        height: Int = 360,
        fillY: (Int, Int) -> UInt8,
        fillCbCr: ((Int, Int) -> (UInt8, UInt8))? = nil
    ) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary, &pb
        )
        guard status == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let ptr = yBase.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let row = y * bpr
                for x in 0..<width {
                    ptr[row + x] = fillY(x, y)
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
            let ptr = uvBase.assumingMemoryBound(to: UInt8.self)
            for y in 0..<uvH {
                let row = y * bpr
                for x in 0..<uvW {
                    let (cb, cr) = fillCbCr?(x, y) ?? (128, 128)
                    ptr[row + x * 2] = cb
                    ptr[row + x * 2 + 1] = cr
                }
            }
        }
        return pb
    }

    private func makeP010Buffer(
        width: Int = 640,
        height: Int = 360,
        fillY10: (Int, Int) -> UInt16
    ) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            attrs as CFDictionary, &pb
        )
        guard status == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
            let ptr = yBase.assumingMemoryBound(to: UInt16.self)
            for y in 0..<height {
                let row = y * stride
                for x in 0..<width {
                    ptr[row + x] = fillY10(x, y) << 6
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
            let ptr = uvBase.assumingMemoryBound(to: UInt16.self)
            for y in 0..<uvH {
                let row = y * stride
                for x in 0..<uvW {
                    ptr[row + x * 2] = 512 << 6
                    ptr[row + x * 2 + 1] = 512 << 6
                }
            }
        }
        return pb
    }

    private func makeBGRABuffer(
        width: Int = 640,
        height: Int = 360,
        fillRGB: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &pb
        )
        guard status == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let row = y * bpr
                for x in 0..<width {
                    let (r, g, b) = fillRGB(x, y)
                    let o = row + x * 4
                    ptr[o] = b; ptr[o + 1] = g; ptr[o + 2] = r; ptr[o + 3] = 255
                }
            }
        }
        return pb
    }

    // MARK: - Duplicate Detection Accuracy Tests

    @Test func detectsExactAndMildCodecNoiseDuplicatesAcrossNV12P010BGRA() throws {
        let detector = DKSuperFrameDuplicateDetector()

        // 1. 8-bit NV12: exact duplicate & mild +/-1..2 B-frame quantization noise.
        let baseY: (Int, Int) -> UInt8 = { x, y in
            let stripe = ((x / 40) + (y / 40)) % 2 == 0 ? 180 : 60
            return UInt8(stripe)
        }
        let a = try #require(makeNV12Buffer(fillY: baseY))
        let aExact = try #require(makeNV12Buffer(fillY: baseY))
        let aNoisy = try #require(makeNV12Buffer(fillY: { x, y in
            let v = Int(baseY(x, y))
            let noise = ((x &* 31 ^ y &* 17) & 3) - 1 // -1..+2 quantization jitter
            return UInt8(max(16, min(235, v + noise)))
        }))

        let dExact = try #require(detector.compare(a, ptsA: 0.0, aExact, ptsB: 0.0417))
        #expect(dExact.isDuplicate == true)
        #expect(dExact.globalMAD == 0)

        let dNoisy = try #require(detector.compare(a, ptsA: 0.0, aNoisy, ptsB: 0.0833))
        #expect(dNoisy.isDuplicate == true)
        #expect(dNoisy.globalMAD < 0.0045)

        // 2. 10-bit P010 near-duplicate.
        let pA = try #require(makeP010Buffer(fillY10: { x, y in UInt16(128 + ((x / 32) % 4) * 180) }))
        let pB = try #require(makeP010Buffer(fillY10: { x, y in
            let v = Int(128 + ((x / 32) % 4) * 180)
            let jitter = ((x + y) & 3) - 1 // +/- 2 in 10-bit
            return UInt16(max(64, min(940, v + jitter)))
        }))
        let dP010 = try #require(detector.compare(pA, ptsA: 1.0, pB, ptsB: 1.0417))
        #expect(dP010.isDuplicate == true)

        // 3. 32-bit BGRA exact duplicate.
        let bA = try #require(makeBGRABuffer(fillRGB: { x, y in (UInt8(x % 200), UInt8(y % 200), 120) }))
        let bB = try #require(makeBGRABuffer(fillRGB: { x, y in (UInt8(x % 200), UInt8(y % 200), 120) }))
        let dBGRA = try #require(detector.compare(bA, ptsA: 2.0, bB, ptsB: 2.0417))
        #expect(dBGRA.isDuplicate == true)
    }

    @Test func rejectsLocalizedAnimeLipFlapEvenOnStaticLetterboxedScene() throws {
        let detector = DKSuperFrameDuplicateDetector()
        // 2.39:1 letterbox bars (top/bottom 46px at video-range black Y=16) + static scene.
        let scene: (Int, Int) -> UInt8 = { x, y in
            if y < 46 || y >= 314 { return 16 }
            return UInt8(90 + (x / 80) * 15)
        }
        let f0 = try #require(makeNV12Buffer(fillY: scene))
        // Localized mouth animation: 36x24px region (~1.2% of frame) opens with contrast change.
        let f1 = try #require(makeNV12Buffer(fillY: { x, y in
            if x >= 300 && x < 336 && y >= 170 && y < 194 {
                return 220
            }
            return scene(x, y)
        }))

        let diff = try #require(detector.compare(f0, ptsA: 0.0, f1, ptsB: 0.0417))
        #expect(diff.isDuplicate == false)
        #expect(diff.maxBlockMAD >= 0.012 || diff.maxBlockChangedRatio >= 0.09)
    }

    @Test func rejectsSlowTwoPixelPanAndPureChromaChange() throws {
        let detector = DKSuperFrameDuplicateDetector()

        // High-contrast vertical bars shifting by just 2 pixels -> slow cinematic pan.
        let pan0 = try #require(makeNV12Buffer(fillY: { x, _ in ((x / 16) % 2 == 0) ? 210 : 40 }))
        let pan1 = try #require(makeNV12Buffer(fillY: { x, _ in (((x + 2) / 16) % 2 == 0) ? 210 : 40 }))
        let panDiff = try #require(detector.compare(pan0, ptsA: 0.0, pan1, ptsB: 0.0417))
        #expect(panDiff.isDuplicate == false)

        // Pure-chroma shift (identical Y plane, red -> cyan lamp on half the frame).
        let c0 = try #require(makeNV12Buffer(fillY: { _, _ in 128 }, fillCbCr: { x, _ in x < 160 ? (90, 210) : (128, 128) }))
        let c1 = try #require(makeNV12Buffer(fillY: { _, _ in 128 }, fillCbCr: { x, _ in x < 160 ? (190, 70) : (128, 128) }))
        let cDiff = try #require(detector.compare(c0, ptsA: 0.0, c1, ptsB: 0.0417))
        #expect(cDiff.isDuplicate == false)
    }

    @Test func resolveLookaheadSkipsOn2sOn3sAndDetectsStaticHold() throws {
        let detector = DKSuperFrameDuplicateDetector()
        let frameA = try #require(makeNV12Buffer(fillY: { x, _ in x < 320 ? 200 : 50 }))
        let frameADup = try #require(makeNV12Buffer(fillY: { x, _ in x < 320 ? 200 : 50 }))
        let frameB = try #require(makeNV12Buffer(fillY: { x, _ in x < 360 ? 200 : 50 }))
        let step = 1.0 / 24.0
        let u = DKGpuColorUniforms()

        // On-2s: [A1(dup), B0(unique)] -> skip 1, target B0 @ 2*step.
        let on2Queue: [(CVPixelBuffer, Double, DKGpuColorUniforms)] = [
            (frameADup, step, u),
            (frameB, 2 * step, u)
        ]
        let on2 = detector.resolveLookahead(currentPixelBuffer: frameA, currentPts: 0.0) { idx in
            idx < on2Queue.count ? on2Queue[idx] : nil
        }
        #expect(on2.plan.skippedDuplicateCount == 1)
        #expect(on2.plan.isStaticHold == false)
        #expect(abs((on2.plan.nextUniquePts ?? -1) - 2 * step) < 1e-6)

        // On-3s: [A1, A2, B0] -> skip 2, target B0 @ 3*step.
        let on3Queue: [(CVPixelBuffer, Double, DKGpuColorUniforms)] = [
            (frameADup, step, u),
            (frameADup, 2 * step, u),
            (frameB, 3 * step, u)
        ]
        let on3 = detector.resolveLookahead(currentPixelBuffer: frameA, currentPts: 0.0) { idx in
            idx < on3Queue.count ? on3Queue[idx] : nil
        }
        #expect(on3.plan.skippedDuplicateCount == 2)
        #expect(on3.plan.isStaticHold == false)
        #expect(abs((on3.plan.nextUniquePts ?? -1) - 3 * step) < 1e-6)

        // Sustained static hold: 5 consecutive future duplicates -> isStaticHold == true.
        let holdQueue: [(CVPixelBuffer, Double, DKGpuColorUniforms)] = (1...5).map { i in
            (frameADup, Double(i) * step, u)
        }
        let hold = detector.resolveLookahead(currentPixelBuffer: frameA, currentPts: 0.0) { idx in
            idx < holdQueue.count ? holdQueue[idx] : nil
        }
        #expect(hold.plan.isStaticHold == true)
        #expect(hold.plan.nextUniquePts == nil)
    }

    // MARK: - Cadence Cross-Frame Interpolation State Machine Tests

    @Test func cadenceAnimeOn2sGlidesMonotonicallyAcrossDuplicateFrame() {
        var cadence = DKSuperFrameCadence(kernelPopLeadSeconds: 0.015)
        let srcDur = 1.0 / 24.0
        let refresh = 1.0 / 120.0

        // Warm up & lock cadence across first 5 source frames starting at 1.0s (realistic non-zero media clock).
        let basePts = 1.0
        for i in 0..<5 {
            let pts = basePts + Double(i) * srcDur
            let t = 10.0 + pts
            _ = cadence.step(
                pts: pts,
                isNewFrame: true,
                masterPos: pts - 0.015,
                uptime: t,
                isSeeking: false,
                isPaused: false,
                playbackRate: 1.0,
                displayRefreshPeriod: refresh,
                mode: .fps120
            )
        }
        #expect(cadence.state == .locked)

        // Now begin an on-2s span: A0 @ base+5*srcDur, A1 (dup) @ base+6*srcDur, B0 @ base+7*srcDur.
        let a0Pts = basePts + 5.0 * srcDur
        let a1Pts = basePts + 6.0 * srcDur
        let b0Pts = basePts + 7.0 * srcDur
        let on2Plan = DKSuperFrameCadence.LookaheadPlan(
            nextUniquePts: b0Pts,
            skippedDuplicateCount: 1,
            isStaticHold: false
        )

        var alphas: [Float] = []
        let startDec = cadence.step(
            pts: a0Pts,
            isNewFrame: true,
            masterPos: a0Pts - 0.015,
            uptime: 10.0 + a0Pts,
            isSeeking: false,
            isPaused: false,
            playbackRate: 1.0,
            displayRefreshPeriod: refresh,
            mode: .fps120,
            lookahead: on2Plan
        )
        #expect(startDec.shouldIngestLookaheadTarget == true)
        #expect(startDec.isSkippedDuplicateFrame == false)
        #expect(abs(startDec.cutSnapAlpha - 0.75) < 1e-4)
        if let a = startDec.synthesisAlpha { alphas.append(a) }

        // 4 in-between 120Hz ticks between A0 and A1.
        for sub in 1..<5 {
            let dt = Double(sub) * refresh
            let d = cadence.step(
                pts: a0Pts,
                isNewFrame: false,
                masterPos: a0Pts - 0.015 + dt,
                uptime: 10.0 + a0Pts + dt,
                isSeeking: false,
                isPaused: false,
                playbackRate: 1.0,
                displayRefreshPeriod: refresh,
                mode: .fps120
            )
            #expect(d.shouldIngestSourceFrame == false)
            if let a = d.synthesisAlpha { alphas.append(a) }
        }

        // Duplicate frame A1 arrives! Must be recognized as interior skipped duplicate with alpha ~0.50.
        #expect(cadence.isInteriorSkippedDuplicate(pts: a1Pts) == true)
        let dupDec = cadence.step(
            pts: a1Pts,
            isNewFrame: true,
            masterPos: a1Pts - 0.015,
            uptime: 10.0 + a1Pts,
            isSeeking: false,
            isPaused: false,
            playbackRate: 1.0,
            displayRefreshPeriod: refresh,
            mode: .fps120
        )
        #expect(dupDec.isSkippedDuplicateFrame == true)
        #expect(dupDec.shouldIngestSourceFrame == false)
        #expect(dupDec.shouldIngestLookaheadTarget == false)
        let dupAlpha = dupDec.synthesisAlpha ?? -1
        #expect(dupAlpha > 0.42 && dupAlpha < 0.58)
        alphas.append(dupAlpha)

        // 4 more 120Hz ticks between A1 and B0.
        for sub in 1..<5 {
            let dt = Double(sub) * refresh
            let d = cadence.step(
                pts: a1Pts,
                isNewFrame: false,
                masterPos: a1Pts - 0.015 + dt,
                uptime: 10.0 + a1Pts + dt,
                isSeeking: false,
                isPaused: false,
                playbackRate: 1.0,
                displayRefreshPeriod: refresh,
                mode: .fps120
            )
            if let a = d.synthesisAlpha { alphas.append(a) }
        }

        // Verify 10 strictly non-decreasing monotonic alpha samples spanning [0.0 -> ~0.9].
        #expect(alphas.count == 10)
        for i in 1..<alphas.count {
            #expect(alphas[i] >= alphas[i - 1] - 1e-4)
        }
        #expect(alphas.first! < 0.05)
        #expect(alphas.last! > 0.85)

        // B0 arrives -> ends [A0, B0] and starts [B0, C0].
        #expect(cadence.isInteriorSkippedDuplicate(pts: b0Pts) == false)
        let c0Pts = basePts + 9.0 * srcDur
        let bDec = cadence.step(
            pts: b0Pts,
            isNewFrame: true,
            masterPos: b0Pts - 0.015,
            uptime: 10.0 + b0Pts,
            isSeeking: false,
            isPaused: false,
            playbackRate: 1.0,
            displayRefreshPeriod: refresh,
            mode: .fps120,
            lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: c0Pts, skippedDuplicateCount: 1, isStaticHold: false)
        )
        #expect(bDec.shouldIngestLookaheadTarget == true)
        #expect(bDec.isSkippedDuplicateFrame == false)
        #expect((bDec.synthesisAlpha ?? 1.0) < 0.08)
    }

    @Test func cadenceStaticHoldPreventsPrematureCreepAndExitsCleanly() {
        var cadence = DKSuperFrameCadence(kernelPopLeadSeconds: 0.015)
        let srcDur = 1.0 / 24.0
        let refresh = 1.0 / 120.0

        for i in 0..<5 {
            let pts = Double(i) * srcDur
            _ = cadence.step(
                pts: pts, isNewFrame: true, masterPos: max(0.001, pts - 0.015), uptime: 5.0 + pts,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: refresh, mode: .fps120
            )
        }
        #expect(cadence.state == .locked)

        // Enter static hold on frame 5 (e.g. frames 5..9 are all identical, frame 10 is B0).
        let holdDec = cadence.step(
            pts: 5 * srcDur, isNewFrame: true, masterPos: 5 * srcDur - 0.015, uptime: 5.0 + 5 * srcDur,
            isSeeking: false, isPaused: false, playbackRate: 1.0,
            displayRefreshPeriod: refresh, mode: .fps120,
            lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: nil, skippedDuplicateCount: 4, isStaticHold: true)
        )
        #expect(cadence.isInStaticHold == true)
        #expect(holdDec.synthesisAlpha == nil)

        // Frame 7 (still duplicate, B0 is now 3 frames ahead -> skipped = 2): MUST stay in static hold!
        let midHold = cadence.step(
            pts: 7 * srcDur, isNewFrame: true, masterPos: 7 * srcDur - 0.015, uptime: 5.0 + 7 * srcDur,
            isSeeking: false, isPaused: false, playbackRate: 1.0,
            displayRefreshPeriod: refresh, mode: .fps120,
            lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: 10 * srcDur, skippedDuplicateCount: 2, isStaticHold: false),
            isDuplicateOfPrevious: true
        )
        #expect(cadence.isInStaticHold == true)
        #expect(midHold.synthesisAlpha == nil)

        // Frame 9 (final frame of static hold, B0 is immediately next -> skipped = 0): exits hold cleanly!
        let exitHold = cadence.step(
            pts: 9 * srcDur, isNewFrame: true, masterPos: 9 * srcDur - 0.015, uptime: 5.0 + 9 * srcDur,
            isSeeking: false, isPaused: false, playbackRate: 1.0,
            displayRefreshPeriod: refresh, mode: .fps120,
            lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: 10 * srcDur, skippedDuplicateCount: 0, isStaticHold: false),
            isDuplicateOfPrevious: true
        )
        #expect(cadence.isInStaticHold == false)
        #expect(exitHold.shouldIngestLookaheadTarget == true)
        #expect(exitHold.synthesisAlpha != nil)
    }

    @Test func cadenceAllows60fpsDuplicatePaddedAnimeOn60HzDisplay() {
        var cadence = DKSuperFrameCadence(kernelPopLeadSeconds: 0.015)
        let srcDur = 1.0 / 60.0
        let refresh = 1.0 / 60.0
        let basePts = 1.0

        // Lock at 60fps container rate with 20fps duplicate-padded anime (`skipped = 2`, 50ms span).
        var lockSpanDec: DKSuperFrameCadence.TickDecision?
        for i in 0..<5 {
            let pts = basePts + Double(i) * srcDur
            lockSpanDec = cadence.step(
                pts: pts, isNewFrame: true, masterPos: pts - 0.015, uptime: 1.0 + pts,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: refresh, mode: .fps120,
                lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: pts + 3 * srcDur, skippedDuplicateCount: 2, isStaticHold: false)
            )
        }
        #expect(cadence.state == .locked)
        // Frame 4 locked and immediately started bridged span [4 -> 7] without highSourceFPS bypass.
        #expect(lockSpanDec?.bypassReason == nil)
        #expect(lockSpanDec?.shouldIngestLookaheadTarget == true)
        #expect(lockSpanDec?.synthesisAlpha != nil)

        // Frame 5 is an interior skipped duplicate inside [4 -> 7] (smooth glide, no bypass).
        let midDec = cadence.step(
            pts: basePts + 5 * srcDur, isNewFrame: true, masterPos: basePts + 5 * srcDur - 0.015, uptime: 1.0 + basePts + 5 * srcDur,
            isSeeking: false, isPaused: false, playbackRate: 1.0,
            displayRefreshPeriod: refresh, mode: .fps120
        )
        #expect(midDec.bypassReason == nil)
        #expect(midDec.isSkippedDuplicateFrame == true)
        #expect(midDec.synthesisAlpha != nil)

        // Frame 7 arrives -> starts next bridged span [7 -> 10].
        let nextDec = cadence.step(
            pts: basePts + 7 * srcDur, isNewFrame: true, masterPos: basePts + 7 * srcDur - 0.015, uptime: 1.0 + basePts + 7 * srcDur,
            isSeeking: false, isPaused: false, playbackRate: 1.0,
            displayRefreshPeriod: refresh, mode: .fps120,
            lookahead: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: basePts + 10 * srcDur, skippedDuplicateCount: 2, isStaticHold: false)
        )
        #expect(nextDec.bypassReason == nil)
        #expect(nextDec.shouldIngestLookaheadTarget == true)
        #expect(nextDec.synthesisAlpha != nil)

        // True 60fps source with `.fps60` target on 120Hz ProMotion MUST auto-bypass as `.highSourceFPS`.
        var target60On120 = DKSuperFrameCadence(kernelPopLeadSeconds: 0.015)
        var bypassCount60 = 0
        for i in 0..<12 {
            let pts = basePts + Double(i) * srcDur
            let d = target60On120.step(
                pts: pts, isNewFrame: true, masterPos: pts - 0.015, uptime: 5.0 + pts,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: 1.0 / 120.0, mode: .fps60
            )
            if d.bypassReason == .highSourceFPS { bypassCount60 += 1 }
        }
        #expect(bypassCount60 >= 6)
    }

    // MARK: - Real Metal GPU Cut-Snap Timing Test

    @Test func metalEngineCutSnapAlphaRespectsBridgedDuplicateOffset() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isSupported(device: device),
              let queue = device.makeCommandQueue(),
              let engine = DKSuperFrameEngine(device: device) else {
            return
        }
        let w = 256, h = 144
        #expect(engine.ensureTargets(width: w, height: h, mode: .fps120))

        let makeSolid: (Float, Float, Float) -> MTLTexture? = { r, g, b in
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .managed
            desc.usage = [.shaderRead]
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            var pixels = [Float16](repeating: 0, count: w * h * 4)
            let hr = Float16(r), hg = Float16(g), hb = Float16(b), ha = Float16(1.0)
            for i in 0..<(w * h) {
                pixels[i * 4] = hr; pixels[i * 4 + 1] = hg; pixels[i * 4 + 2] = hb; pixels[i * 4 + 3] = ha
            }
            pixels.withUnsafeBytes { raw in
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 8)
            }
            return tex
        }

        // Hard cut from bright warm shot (prev) to dark cool shot (curr).
        let srcA = try #require(makeSolid(0.85, 0.70, 0.20))
        let srcB = try #require(makeSolid(0.10, 0.20, 0.65))

        let blitCopy: (MTLCommandBuffer, MTLTexture, MTLTexture) -> Void = { cb, src, dst in
            if let blit = cb.makeBlitCommandEncoder() {
                blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: w, height: h, depth: 1),
                          to: dst, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
            }
        }

        // Cold-start lookahead pair ingest: seed A -> extract features -> swap -> upload B -> flow analysis.
        let cb1 = try #require(queue.makeCommandBuffer())
        blitCopy(cb1, srcA, try #require(engine.currentFrameTexture))
        engine.markCurrentFrameValid(pts: 0.0)
        #expect(engine.hasCurrentFrame(atPts: 0.0) == true)
        engine.encodeFeatureExtractionOnly(commandBuffer: cb1)
        engine.advanceHistorySlot()
        blitCopy(cb1, srcB, try #require(engine.currentFrameTexture))
        engine.markCurrentFrameValid(pts: 0.0833)
        #expect(engine.hasCurrentFrame(atPts: 0.0833) == true)
        engine.encodeFlowAnalysis(commandBuffer: cb1, mode: .fps120)
        cb1.commit()
        cb1.waitUntilCompleted()

        let stats = try #require(engine.latestSceneCutStats())
        #expect(stats.isCut == 1)

        let readCenterR: (MTLTexture) -> Float = { tex in
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
            desc.storageMode = .shared
            guard let tmp = device.makeTexture(descriptor: desc), let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return -1 }
            blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: w / 2, y: h / 2, z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: tmp, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            var px = [Float16](repeating: 0, count: 4)
            tmp.getBytes(&px, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            return Float(px[0])
        }

        // With cutSnapAlpha = 0.75 (on-2s bridged cut): alpha=0.60 MUST stay on shot A (R ~ 0.85),
        // while alpha=0.85 MUST snap to shot B (R ~ 0.10).
        let cb2 = try #require(queue.makeCommandBuffer())
        let resBefore = try #require(engine.encodeSynthesize(commandBuffer: cb2, alpha: 0.60, mode: .fps120, cutSnapAlpha: 0.75))
        cb2.commit()
        cb2.waitUntilCompleted()
        #expect(readCenterR(resBefore.texture) > 0.70)

        let cb3 = try #require(queue.makeCommandBuffer())
        let resAfter = try #require(engine.encodeSynthesize(commandBuffer: cb3, alpha: 0.85, mode: .fps120, cutSnapAlpha: 0.75))
        cb3.commit()
        cb3.waitUntilCompleted()
        #expect(readCenterR(resAfter.texture) < 0.25)
    }
}
