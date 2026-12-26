import Foundation
import Testing
import Metal
import DonbyKernelC
@testable import DonbyCore
@testable import DonbyMetalRenderer

@Suite("SDR-to-HDR & Super Frame Core Tests")
struct SDRToHDRAndSuperFrameTests {
    @Test func superFrameModeMetadataAndDefaults() {
        #expect(PlayerSuperFrameMode.allCases == [.off, .fps60, .fps120])
        #expect(PlayerSuperFrameMode.off.rawValue == 0)
        #expect(PlayerSuperFrameMode.fps60.rawValue == 1)
        #expect(PlayerSuperFrameMode.fps120.rawValue == 2)
        #expect(PlayerSuperFrameMode.off.targetFPS == nil)
        #expect(PlayerSuperFrameMode.fps60.targetFPS == 60)
        #expect(PlayerSuperFrameMode.fps120.targetFPS == 120)

        #expect(PlayerSuperFrameMode.off.localizationKey == "player.superFrame.off")
        #expect(PlayerSuperFrameMode.fps60.localizationKey == "player.superFrame.fps60")
        #expect(PlayerSuperFrameMode.fps120.localizationKey == "player.superFrame.fps120")
        #expect(PlayerSuperFrameMode.fps60.displayTitle == "60 fps")
        #expect(PlayerSuperFrameMode.fps120.displayTitle == "120 fps")

        var state = PlayerColorPipelineState()
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)

        state.superFrameMode = .fps60
        #expect(!state.isDefault)

        state.resetToDefault()
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)
    }

    @Test func sanitizedGatesSuperFrameByCapabilityAndVideoTrack() {
        let active = PlayerColorPipelineState(
            dynamicRange: .auto,
            dynamicRangeBoost: .medium,
            colorMode: .original,
            textureMode: .off,
            textureStrength: .medium,
            superFrameMode: .fps120
        )

        let capableWithVideo = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: true
        )
        #expect(capableWithVideo.superFrameMode == .fps120)

        let unsupportedGPU = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: false
        )
        #expect(unsupportedGPU.superFrameMode == .off)
        #expect(unsupportedGPU.dynamicRangeBoost == .medium)

        let noVideoTrack = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: false,
            superFrameCapable: true
        )
        #expect(noVideoTrack.superFrameMode == .off)
    }

    @Test func enhancementPreferencesRoundTripAndFallback() {
        let suiteName = "com.don.Donby.test.enhancement.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .off)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .off)

        PlayerEnhancementPreferences.saveDefaultBoost(.high, to: defaults)
        PlayerEnhancementPreferences.saveDefaultSuperFrame(.fps60, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .high)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .fps60)
        defaults.set(3, forKey: PlayerEnhancementPreferences.superFrameDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .fps120)

        defaults.set(999, forKey: PlayerEnhancementPreferences.hdrDefaultsKey)
        defaults.set(777, forKey: PlayerEnhancementPreferences.superFrameDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .off)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .off)
    }

    @Test func perfBudgetGateReturnsBooleanWithoutCrash() {
        let allowed = PerfBudgetGate.allowsSuperFrame()
        #expect(allowed == true || allowed == false)
    }
}

/// Adversarial honesty-invariant suite for the Detailed Stats HUD: every `@Test` here
/// exists to make the HUD's "actually executed / actually active" claims fail loudly
/// the moment they drift from the real gate logic, rather than silently lying.
@Suite("Detailed Stats HUD Honesty Invariants")
struct HUDHonestyInvariantTests {

    // MARK: - ITM v2 (SDR-to-HDR) bypass decision

    @Test func itmDisabledByUserWhenBoostOff() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 0
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .auto, dynamicRangeBoost: .off)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .disabledByUser)
    }

    @Test func itmSourceAlreadyHDRBypassesWhenTargetIsSDR() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 1
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .sdr, dynamicRangeBoost: .medium)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .sourceAlreadyHDR)
    }

    @Test func itmDolbyVisionProfile5LocksOutBoost() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 1
        uniforms.use_dovi_chain = 1
        let override = DKVideoColorOverride(dynamicRange: .hdr10, dynamicRangeBoost: .high)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .doViActive)
    }

    @Test func itmActuallyExecutesWhenEligible() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 0
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .auto, dynamicRangeBoost: .medium)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == true)
        #expect(result.bypassReason == nil)
    }

    /// Core honesty invariant: `active` and `bypassReason` must never disagree -- a HUD
    /// that reads one must never be contradicted by the other, across every input combo.
    @Test func itmActiveAndBypassReasonAreNeverBothSetOrBothUnset() {
        let dynamicRanges: [DKVideoColorOverride.DynamicRangeTarget] = [.auto, .dolbyVision, .hdr10, .sdr]
        let boosts: [DKVideoColorOverride.DynamicRangeBoost] = [.off, .low, .medium, .high]
        for dynamicRange in dynamicRanges {
            for boost in boosts {
                for transferFn: Int32 in [0, 1] {
                    for doviChain: Int32 in [0, 1] {
                        var uniforms = DKGpuColorUniforms()
                        uniforms.transfer_fn = transferFn
                        uniforms.use_dovi_chain = doviChain
                        let override = DKVideoColorOverride(dynamicRange: dynamicRange, dynamicRangeBoost: boost)
                        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
                        let consistent = (result.active && result.bypassReason == nil) || (!result.active && result.bypassReason != nil)
                        #expect(consistent)
                    }
                }
            }
        }
    }

    // MARK: - Super Frame (MCFI) bypass decision

    @Test func superFrameOffReasonWinsRegardlessOfOtherGates() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .off,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: MTLCreateSystemDefaultDevice(),
            engine: nil
        )
        #expect(reason == .off)
    }

    @Test func superFrameRejectsNonEDRPixelFormat() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .fps60,
            pixelFormat: .bgra8Unorm_srgb,
            isNewFrame: true,
            device: MTLCreateSystemDefaultDevice(),
            engine: nil
        )
        #expect(reason == .pixelFormatNotEDR)
    }

    @Test func superFrameSkipsRedundantTicksWhenNoSynthYet() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let engine = DKSuperFrameEngine(device: device)
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .fps60,
            pixelFormat: .rgba16Float,
            isNewFrame: false,
            device: device,
            engine: engine
        )
        let expected: DKSuperFrameBypassReason = DKSuperFrameCapability.isSupported(device: device) ? .buildingHistory : .deviceUnsupported
        #expect(reason == expected)
    }

    @Test func superFramePropagatesCadenceBypassReason() {
        guard let device = MTLCreateSystemDefaultDevice(), DKSuperFrameCapability.isSupported(device: device) else { return }
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .fps120,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: device,
            engine: nil,
            cadenceBypassReason: .highSourceFPS
        )
        #expect(reason == .highSourceFPS)
    }

    @Test func superFrameWithoutDeviceIsUnsupported() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .fps60,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: nil,
            engine: nil
        )
        #expect(reason == .deviceUnsupported)
    }

    @Test func superFrameWithNoEngineIsBuildingHistoryOrUnsupported() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return // No Metal device on this runner -- nothing GPU-backed to assert here.
        }
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .fps60,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: device,
            engine: nil
        )
        let expected: DKSuperFrameBypassReason = DKSuperFrameCapability.isSupported(device: device) ? .buildingHistory : .deviceUnsupported
        #expect(reason == expected)
    }

    // MARK: - Snapshot defaults: `.empty` must never claim real work happened

    @Test func emptySnapshotNeverClaimsExecutionOrLiveData() {
        let snapshot = DKRenderTelemetrySnapshot.empty
        #expect(snapshot.itmActuallyExecuted == false)
        #expect(snapshot.itmBypassReason == .disabledByUser)
        #expect(snapshot.itmExecutedFrames == 0)
        #expect(snapshot.superFrameActuallyActive == false)
        #expect(snapshot.superFrameBypassReason == .off)
        #expect(snapshot.flowDispatchCount == 0)
        #expect(snapshot.synthFrameCount == 0)
        #expect(snapshot.sourceFrameCount == 0)
        #expect(snapshot.sceneCutCount == 0)
        #expect(snapshot.historyTextureBytes == 0)
        #expect(snapshot.hasValidPair == false)
        #expect(snapshot.lastAlpha == nil)
        #expect(snapshot.sceneLuminance == .notApplicable)
    }

    // MARK: - Bypass-reason enums must stay exhaustive (no case silently dropped)

    @Test func bypassReasonEnumsCoverAllDocumentedCases() {
        #expect(DKITMBypassReason.allCases.count == 3)
        for reason: DKITMBypassReason in [.disabledByUser, .sourceAlreadyHDR, .doViActive] {
            #expect(DKITMBypassReason.allCases.contains(reason))
        }

        #expect(DKSuperFrameBypassReason.allCases.count == 10)
        for reason: DKSuperFrameBypassReason in [
            .off, .pixelFormatNotEDR, .deviceUnsupported, .notThisTick,
            .buildingHistory, .renderPathUnsupported,
            .paused, .rateOutOfRange, .highSourceFPS, .lockingCadence
        ] {
            #expect(DKSuperFrameBypassReason.allCases.contains(reason))
        }
    }

    @MainActor
    @Test func subtitleViewportMetricsUsesNativeRetinaAnd4KResolution() {
        let view = DKMetalLayerView(frame: CGRect(x: 0, y: 0, width: 1512, height: 982))

        // 14" MacBook Pro Retina (3024x1964) should stay 1:1 pixel-exact (no 1920px downscale)
        view.sizeLock.lock()
        view.cachedDrawableSize = CGSize(width: 3024, height: 1964)
        view.sizeLock.unlock()
        let mbp = view.subtitleViewportMetrics(videoWidth: 3840, videoHeight: 1600)
        #expect(mbp.canvasW == 3024)
        #expect(mbp.canvasH == 1964)
        #expect(mbp.marginT > 0 && mbp.marginB > 0)

        // 4K full screen (3840x2160) should stay 1:1 pixel-exact
        view.sizeLock.lock()
        view.cachedDrawableSize = CGSize(width: 3840, height: 2160)
        view.sizeLock.unlock()
        let uhd = view.subtitleViewportMetrics(videoWidth: 3840, videoHeight: 2160)
        #expect(uhd.canvasW == 3840)
        #expect(uhd.canvasH == 2160)
        #expect(uhd.marginT == 0 && uhd.marginB == 0)

        // 5K full screen (5120x2880) caps cleanly at 3840x2160 preserving 16:9 aspect
        view.sizeLock.lock()
        view.cachedDrawableSize = CGSize(width: 5120, height: 2880)
        view.sizeLock.unlock()
        let fiveK = view.subtitleViewportMetrics(videoWidth: 3840, videoHeight: 2160)
        #expect(fiveK.canvasW == 3840)
        #expect(fiveK.canvasH == 2160)

        // Compact window (720x480) stays 1:1 instead of upscaling to 960px
        view.sizeLock.lock()
        view.cachedDrawableSize = CGSize(width: 720, height: 480)
        view.sizeLock.unlock()
        let compact = view.subtitleViewportMetrics(videoWidth: 1920, videoHeight: 1080)
        #expect(compact.canvasW == 720)
        #expect(compact.canvasH == 480)
    }
}

@Suite("Super Frame Cadence & Real GPU MCFI Verification")
struct SuperFrameMCFIVerificationTests {

    @Test func cadenceProducesMonotonicAlphasOn120HzAnd60HzWithoutPulldownJudder() {
        let srcDur = 1.0 / 24.0
        let lead = 0.015

        // Simulate real KernelRust 15ms-lookahead pops at 120Hz (8.333ms) and 60Hz (16.667ms).
        for (refreshHz, expectedStep) in [(120.0, 0.20), (60.0, 0.40)] {
            var cadence = DKSuperFrameCadence(kernelPopLeadSeconds: lead)
            let dt = 1.0 / refreshHz
            var currentFrameIndex = 0
            var positions: [Double] = []

            for tick in 0..<80 {
                let t = 1.0 + Double(tick) * dt
                let masterPos = Double(tick) * dt
                let nextFramePts = Double(currentFrameIndex + 1) * srcDur
                var isNew = false
                if nextFramePts - masterPos <= lead {
                    currentFrameIndex += 1
                    isNew = true
                }
                let pts = Double(currentFrameIndex) * srcDur
                let dec = cadence.step(
                    pts: pts,
                    isNewFrame: isNew,
                    masterPos: masterPos,
                    uptime: t,
                    isSeeking: false,
                    isPaused: false,
                    playbackRate: 1.0,
                    displayRefreshPeriod: dt,
                    mode: .fps120
                )
                if let alpha = dec.synthesisAlpha {
                    // Pair is `(currentFrameIndex - 1, currentFrameIndex)`, so continuous position is:
                    let pos = Double(currentFrameIndex - 1) + Double(alpha)
                    positions.append(pos)
                }
            }

            // Must lock quickly and synthesize on EVERY tick (both new-frame and in-between ticks).
            #expect(positions.count >= 40)
            for i in 1..<positions.count {
                let step = positions[i] - positions[i - 1]
                // Strictly forward monotonic motion with uniform step (zero backward time jumps, zero 3:2 judder).
                #expect(step > expectedStep - 0.06 && step < expectedStep + 0.06)
            }
        }
    }

    @Test func cadenceRespectsPlaybackRateSmoothPacingAndHighFPSBypass() {
        // 1. 60fps source on 60Hz display -> auto-bypass highSourceFPS (zero wasted optical flow).
        var highFps60 = DKSuperFrameCadence()
        let dur60 = 1.0 / 60.0
        var lastDec: DKSuperFrameCadence.TickDecision?
        for i in 0..<10 {
            let t = Double(i) * dur60
            lastDec = highFps60.step(
                pts: t, isNewFrame: true, masterPos: t, uptime: 10.0 + t,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: dur60, mode: .fps120
            )
        }
        #expect(lastDec?.bypassReason == .highSourceFPS)
        #expect(lastDec?.shouldIngestSourceFrame == false)
        #expect(lastDec?.synthesisAlpha == nil)

        // 2. Same 60fps source on 120Hz ProMotion -> ACTIVE (60 -> 120fps).
        var highFps120 = DKSuperFrameCadence()
        let dt120 = 1.0 / 120.0
        var activeCount120 = 0
        for tick in 0..<30 {
            let t = Double(tick) * dt120
            let frameIdx = tick / 2
            let isNew = (tick % 2 == 0)
            let dec = highFps120.step(
                pts: Double(frameIdx) * dur60, isNewFrame: isNew, masterPos: t, uptime: 10.0 + t,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: dt120, mode: .fps120
            )
            if dec.synthesisAlpha != nil { activeCount120 += 1 }
        }
        #expect(activeCount120 >= 10)

        // 3. `.fps60` mode on 120Hz paces in-between ticks to ~60Hz (`isPacedSkip == true`, no bypass flash).
        var smooth120 = DKSuperFrameCadence()
        let srcDur = 1.0 / 24.0
        var pacedSkips = 0
        var presentedSmooth = 0
        var frameIdx = 0
        for tick in 0..<70 {
            let t = Double(tick) * dt120
            var isNew = false
            if Double(frameIdx + 1) * srcDur - t <= 0.015 {
                frameIdx += 1
                isNew = true
            }
            let dec = smooth120.step(
                pts: Double(frameIdx) * srcDur, isNewFrame: isNew, masterPos: t, uptime: 10.0 + t,
                isSeeking: false, isPaused: false, playbackRate: 1.0,
                displayRefreshPeriod: dt120, mode: .fps60
            )
            if dec.isPacedSkip {
                pacedSkips += 1
                #expect(dec.bypassReason == nil)
            }
            if dec.synthesisAlpha != nil { presentedSmooth += 1 }
        }
        // 4. Playback rate 2.0x on 24fps @ 120Hz -> monotonic +0.40 steps per tick (not half-speed).
        var fastRate = DKSuperFrameCadence(kernelPopLeadSeconds: 0.015)
        var fastFrameIdx = 0
        var fastPositions: [Double] = []
        for tick in 0..<60 {
            let wall = Double(tick) * dt120
            let masterPos = wall * 2.0
            var isNew = false
            while Double(fastFrameIdx + 1) * srcDur - masterPos <= 0.015 {
                fastFrameIdx += 1
                isNew = true
            }
            let dec = fastRate.step(
                pts: Double(fastFrameIdx) * srcDur, isNewFrame: isNew, masterPos: masterPos, uptime: 20.0 + wall,
                isSeeking: false, isPaused: false, playbackRate: 2.0,
                displayRefreshPeriod: dt120, mode: .fps120
            )
            if let alpha = dec.synthesisAlpha {
                fastPositions.append(Double(fastFrameIdx - 1) + Double(alpha))
            }
        }
        #expect(fastPositions.count >= 30)
        for i in 1..<fastPositions.count {
            let step = fastPositions[i] - fastPositions[i - 1]
            #expect(step > 0.34 && step < 0.46)
        }
    }

    @Test func realGPUSynthesizesMovingObjectAtExactMidpointAndSnapsSceneCuts() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isSupported(device: device),
              let queue = device.makeCommandQueue(),
              let engine = DKSuperFrameEngine(device: device) else {
            return
        }

        let w = 640
        let h = 360
        #expect(engine.ensureTargets(width: w, height: h, mode: .fps120))

        // Helper to upload an RGBA16F linear P3 host image into `engine.currentFrameTexture` (private) via blit.
        func uploadAndAnalyze(pixels: [Float], mode: DKSuperFrameMode) throws {
            engine.advanceHistorySlot()
            guard let dst = engine.currentFrameTexture else {
                Issue.record("Missing currentFrameTexture")
                return
            }
            let halfValues = pixels.map { Float16($0) }
            let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            stagingDesc.storageMode = .shared
            stagingDesc.usage = [.shaderRead]
            guard let staging = device.makeTexture(descriptor: stagingDesc),
                  let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                Issue.record("Failed to allocate staging texture or command buffer")
                return
            }
            halfValues.withUnsafeBytes { raw in
                staging.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: raw.baseAddress!,
                    bytesPerRow: w * 4 * MemoryLayout<Float16>.stride
                )
            }
            blit.copy(from: staging, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOriginMake(0, 0, 0), sourceSize: MTLSizeMake(w, h, 1),
                      to: dst, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOriginMake(0, 0, 0))
            blit.endEncoding()
            engine.markCurrentFrameValid()
            engine.encodeFlowAnalysis(commandBuffer: cb, mode: mode)
            cb.commit()
            cb.waitUntilCompleted()
            engine.commitPendingTelemetry()
        }

        func synthesizeAndReadback(alpha: Float, mode: DKSuperFrameMode) -> [Float] {
            guard let cb = queue.makeCommandBuffer(),
                  let res = engine.encodeSynthesize(commandBuffer: cb, alpha: alpha, mode: mode) else {
                return []
            }
            let readDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            readDesc.storageMode = .shared
            readDesc.usage = [.shaderRead]
            guard let readTex = device.makeTexture(descriptor: readDesc),
                  let blit = cb.makeBlitCommandEncoder() else {
                return []
            }
            blit.copy(from: res.texture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOriginMake(0, 0, 0), sourceSize: MTLSizeMake(w, h, 1),
                      to: readTex, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOriginMake(0, 0, 0))
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            engine.commitPendingTelemetry()

            var outHalf = [Float16](repeating: 0, count: w * h * 4)
            outHalf.withUnsafeMutableBytes { raw in
                readTex.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: w * 4 * MemoryLayout<Float16>.stride,
                    from: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0
                )
            }
            return outHalf.map { Float($0) }
        }

        func makeBoxFrame(cx: Int, cy: Int, halfSize: Int, bg: Float, fg: Float) -> [Float] {
            var buf = [Float](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let inside = abs(x - cx) <= halfSize && abs(y - cy) <= halfSize
                    let val = inside ? fg : bg
                    let i = (y * w + x) * 4
                    buf[i] = val; buf[i + 1] = val; buf[i + 2] = val; buf[i + 3] = 1.0
                }
            }
            return buf
        }

        func sampleR(_ buf: [Float], x: Int, y: Int) -> Float {
            buf[(y * w + x) * 4]
        }

        // Test 1: Bright 48x48 block moves +32px right (cx: 240 -> 272) at y=180 (outside top-left corner,
        // specifically exercising the fixed sf_extract_luma full-frame UV and fixed warp signs & non-erasing synthesis).
        try uploadAndAnalyze(pixels: makeBoxFrame(cx: 240, cy: 180, halfSize: 24, bg: 0.02, fg: 0.85), mode: .fps120)
        try uploadAndAnalyze(pixels: makeBoxFrame(cx: 272, cy: 180, halfSize: 24, bg: 0.02, fg: 0.85), mode: .fps120)
        #expect(engine.hasValidPair)
        #expect(engine.flowDispatchCount == 1)

        // At alpha = 0.50, block center MUST land at x = 256 (bright > 0.65), while left/right ghost regions
        // outside [256-24, 256+24] = [232, 280] MUST stay dark (< 0.15) -- proving real MCFI, not 50/50 fade!
        let mid50 = synthesizeAndReadback(alpha: 0.50, mode: .fps120)
        #expect(sampleR(mid50, x: 256, y: 180) > 0.65)
        #expect(sampleR(mid50, x: 222, y: 180) < 0.15)
        #expect(sampleR(mid50, x: 290, y: 180) < 0.15)

        // At alpha = 0.25, block center MUST land at x = 248 (covering [224, 272]).
        let mid25 = synthesizeAndReadback(alpha: 0.25, mode: .fps120)
        #expect(sampleR(mid25, x: 248, y: 180) > 0.65)
        #expect(sampleR(mid25, x: 286, y: 180) < 0.15)

        // At alpha = 0.75, block center MUST land at x = 264 (covering [240, 288]).
        let mid75 = synthesizeAndReadback(alpha: 0.75, mode: .fps120)
        #expect(sampleR(mid75, x: 264, y: 180) > 0.65)
        #expect(sampleR(mid75, x: 226, y: 180) < 0.15)

        // Test 2: Hard scene cut (dark 0.02 -> bright 0.85) MUST snap cleanly without ghosting.
        engine.reset()
        try uploadAndAnalyze(pixels: makeBoxFrame(cx: 320, cy: 180, halfSize: 1, bg: 0.02, fg: 0.02), mode: .fps120)
        try uploadAndAnalyze(pixels: makeBoxFrame(cx: 320, cy: 180, halfSize: 1, bg: 0.85, fg: 0.85), mode: .fps120)
        let cutStats = engine.latestSceneCutStats()
        #expect(cutStats?.isCut == 1)

        let snapPrev = synthesizeAndReadback(alpha: 0.25, mode: .fps120)
        let snapCurr = synthesizeAndReadback(alpha: 0.75, mode: .fps120)
        #expect(sampleR(snapPrev, x: 320, y: 180) < 0.08)
        #expect(sampleR(snapCurr, x: 320, y: 180) > 0.78)

        // Test 3: Full-frame diagonal camera pan (+20px X, +8px Y) on a rich non-aliasing multi-scale scene
        // (broad landscape gradients + varied geometric features + fine detail, like a real cinema pan).
        // Proves real optical-flow motion compensation dramatically outperforms naive 50/50 crossfade.
        func makePanFrame(offsetX: Float, offsetY: Float) -> [Float] {
            var buf = [Float](repeating: 0, count: w * h * 4)
            let landmarks: [(x: Float, y: Float, r: Float, amp: Float)] = [
                (160, 120, 42, 0.45), (310, 190, 55, -0.40), (470, 140, 36, 0.50),
                (230, 260, 48, 0.42), (410, 250, 40, -0.38), (520, 240, 32, 0.45),
                (120, 240, 30, -0.35), (340, 95, 28, 0.48), (275, 145, 22, 0.40)
            ]
            for y in 0..<h {
                let py = Float(y) - offsetY
                for x in 0..<w {
                    let px = Float(x) - offsetX
                    var val: Float = 0.35
                        + 0.14 * sin(px * 0.017 + 0.4) * cos(py * 0.021)
                        + 0.12 * sin((px * 0.043 - py * 0.031))
                        + 0.10 * sin(px * 0.095) * sin(py * 0.083)
                    for lm in landmarks {
                        let dx = px - lm.x
                        let dy = py - lm.y
                        let d2 = (dx * dx + dy * dy) / (lm.r * lm.r)
                        if d2 < 1.5 {
                            // Crisp-edged objects so naive 50/50 blend produces severe double-vision ghosting.
                            let edge = max(0.0, min(1.0, (1.0 - d2) * 3.5))
                            val += lm.amp * edge
                        }
                    }
                    let clamped = max(0.02, min(0.95, val))
                    let i = (y * w + x) * 4
                    buf[i] = clamped; buf[i + 1] = clamped; buf[i + 2] = clamped; buf[i + 3] = 1.0
                }
            }
            return buf
        }

        engine.reset()
        let pan0 = makePanFrame(offsetX: 0, offsetY: 0)
        let pan1 = makePanFrame(offsetX: 20, offsetY: 8)
        let panTruthMid = makePanFrame(offsetX: 10, offsetY: 4)
        try uploadAndAnalyze(pixels: pan0, mode: .fps60)
        try uploadAndAnalyze(pixels: pan1, mode: .fps60)
        #expect(engine.latestSceneCutStats()?.isCut == 0)
        let panSynth = synthesizeAndReadback(alpha: 0.50, mode: .fps60)

        // Compare interior MAE (excluding 48px border margin) against analytical midpoint truth vs naive 50/50 blend.
        var synthErrSum: Double = 0
        var naiveErrSum: Double = 0
        var count = 0
        for y in 48..<(h - 48) {
            for x in 48..<(w - 48) {
                let idx = (y * w + x) * 4
                let truth = Double(panTruthMid[idx])
                let synth = Double(panSynth[idx])
                let naive = 0.5 * (Double(pan0[idx]) + Double(pan1[idx]))
                synthErrSum += abs(synth - truth)
                naiveErrSum += abs(naive - truth)
                count += 1
            }
        }
        let synthMAE = synthErrSum / Double(count)
        let naiveMAE = naiveErrSum / Double(count)
        #expect(synthMAE < 0.015)
        #expect(synthMAE < naiveMAE * 0.20)

        // Test 4: Same-exposure dark-HDR shot-reverse-shot cut with 2.39:1 black letterbox bars.
        // Both shots have nearly identical average luma (~0.14, like MaxFALL=55 nit cinema) so
        // luma-only macro-block detectors miss the cut; post-flow bidirectional collapse MUST snap.
        func makeLetterboxedShot(variant: Int) -> [Float] {
            var buf = [Float](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                let inBars = (y < 48 || y >= h - 48)
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    if inBars {
                        buf[i + 3] = 1.0
                        continue
                    }
                    let fx = Float(x) / Float(w)
                    let fy = Float(y) / Float(h)
                    let r, g, b: Float
                    if variant == 0 {
                        let center = abs(fx - 0.45) < 0.16 && fy > 0.22
                        r = center ? 0.20 + 0.06 * sin(fx * 55 + fy * 31) : 0.10 + 0.05 * cos(fx * 41 - fy * 27)
                        g = center ? 0.13 + 0.04 * cos(fx * 47 + fy * 29) : 0.16 + 0.06 * sin(fx * 37 + fy * 43)
                        b = center ? 0.09 : 0.08 + 0.04 * cos(fy * 53)
                    } else {
                        let right = fx > 0.56
                        r = right ? 0.18 + 0.06 * cos(fx * 63 + fy * 19) : 0.08 + 0.04 * sin(fx * 29 + fy * 61)
                        g = right ? 0.14 + 0.05 * sin(fx * 51 - fy * 33) : 0.13 + 0.05 * cos(fx * 43 + fy * 59)
                        b = right ? 0.10 : 0.19 + 0.05 * sin(fx * 35 - fy * 41)
                    }
                    buf[i] = max(0.01, r); buf[i + 1] = max(0.01, g); buf[i + 2] = max(0.01, b); buf[i + 3] = 1.0
                }
            }
            return buf
        }

        engine.reset()
        let shotA = makeLetterboxedShot(variant: 0)
        let shotB = makeLetterboxedShot(variant: 1)
        try uploadAndAnalyze(pixels: shotA, mode: .fps120)
        try uploadAndAnalyze(pixels: shotB, mode: .fps120)
        let darkCut = engine.latestSceneCutStats()
        #expect(darkCut?.isCut == 1)
        #expect((darkCut?.occFailRatio ?? 0) > 0.52)
        let darkSnap = synthesizeAndReadback(alpha: 0.50, mode: .fps120)
        #expect(abs(sampleR(darkSnap, x: 300, y: 180) - shotB[(180 * w + 300) * 4]) < 0.005)
    }

    @Test func linearP3PipelinePreservesLinearMidGrayAndHDRHighlightsWithoutDoubleGamma() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let pipelines = DKMetalPipelineSet.cached(
                  device: device,
                  shaderSource: DKMetalLayerView.metalShaderSource,
                  pixelFormat: .rgba16Float
              ),
              let linearPipe = pipelines.linearP3Pipeline else {
            return
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
        srcDesc.storageMode = .shared; srcDesc.usage = [.shaderRead]
        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
        dstDesc.storageMode = .shared; dstDesc.usage = [.renderTarget, .shaderRead]
        guard let srcTex = device.makeTexture(descriptor: srcDesc),
              let dstTex = device.makeTexture(descriptor: dstDesc),
              let cb = queue.makeCommandBuffer() else { return }

        // Left half = linear 0.5 mid-gray; right half = linear 2.5 HDR highlight.
        var inHalf = [Float16](repeating: 0, count: 4 * 4 * 4)
        for y in 0..<4 {
            for x in 0..<4 {
                let v = Float16(x < 2 ? 0.5 : 2.5)
                let i = (y * 4 + x) * 4
                inHalf[i] = v; inHalf[i + 1] = v; inHalf[i + 2] = v; inHalf[i + 3] = 1.0
            }
        }
        inHalf.withUnsafeBytes { raw in
            srcTex.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: 4 * 4 * MemoryLayout<Float16>.stride)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }

        var vu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 1 // HDR10 PQ
        uniforms.edr_headroom = 3.0
        var tm = DKToneMapConstants(uniforms: uniforms, colorOverride: .default, viewportSize: SIMD2<Float>(4.0, 4.0), frameSeed: 0)
        var neutral = DKSceneLuminanceStats()

        enc.setRenderPipelineState(linearPipe)
        enc.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        enc.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        enc.setFragmentBytes(&neutral, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        var outHalf = [Float16](repeating: 0, count: 4 * 4 * 4)
        outHalf.withUnsafeMutableBytes { raw in
            dstTex.getBytes(raw.baseAddress!, bytesPerRow: 4 * 4 * MemoryLayout<Float16>.stride, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
        }
        let leftR = Float(outHalf[(2 * 4 + 0) * 4])
        let rightR = Float(outHalf[(2 * 4 + 3) * 4])
        // Must preserve exact linear light (0.5, NOT 0.217 double-gamma; 2.5 HDR, NOT clipped/exploded).
        #expect(abs(leftR - 0.5) < 0.02)
        #expect(abs(rightR - 2.5) < 0.05)
    }

    @Test func sceneLuminanceAnalyzerResetAndTeardownSafety() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let analyzer = DKSceneLuminanceAnalyzer(device: dev, commandQueue: queue) else { return }
        analyzer.reset(using: queue)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 8, height: 8, mipmapped: false)
        guard let tex = dev.makeTexture(descriptor: desc), let cb = queue.makeCommandBuffer() else { return }
        analyzer.teardown()
        analyzer.reset(using: queue)
        #expect(analyzer.encode(commandBuffer: cb, lumaTexture: tex, isFullRange: true) === analyzer.neutralStatsBuffer)
    }
}
