import AppKit
import CoreVideo
import Metal
import MetalPerformanceShaders
import simd
import DonbyKernelC

// MARK: - Super Frame (MCFI) Ingest, Synthesis & Linear Display P3 Presentation

/// Future unique-content frame target paired with the current source frame for zero-lag
/// cross-frame interpolation across duplicate anime frames.
internal struct DKSuperFrameLookaheadTarget {
    let pixelBuffer: CVPixelBuffer
    let pts: Double
    let colorUniforms: DKGpuColorUniforms
}

/// Compact per-frame Super Frame render parameters passed through `renderFrame`.
internal struct DKSuperFrameRenderRequest {
    var shouldIngest: Bool = true
    var synthesisAlpha: Float? = nil
    var cadenceBypassReason: DKSuperFrameBypassReason? = nil
    var sourcePts: Double? = nil
    var lookaheadTarget: DKSuperFrameLookaheadTarget? = nil
    var cutSnapAlpha: Float = 0.5
}

extension DKMetalLayerView {

    /// Outcome of an interpolated frame presentation call.
    public struct InterpolatedRenderResult: Sendable, Equatable {
        public let presented: Bool
        /// `true` when `sf_synthesize_mcfi` actually synthesized an intermediate motion frame;
        /// `false` when an exact boundary base frame (`prevRGBA` / `currRGBA`) was presented.
        public let synthesized: Bool
    }

    /// Presents an interpolated (or boundary-snapped) Super Frame between `prevRGBA` and
    /// `currRGBA` using the dedicated linear Display P3 pipeline (`pipelineLinearP3`),
    /// preserving exact EDR headroom, HDR/SDR transfer behavior, live ITM scene luminance,
    /// and crisp subtitle overlays with zero double-gamma corruption.
    @discardableResult
    public func renderInterpolatedFrame(alpha: Float, cutSnapAlpha: Float = 0.5) -> InterpolatedRenderResult {
        guard renderLock.try() else {
            setRenderSkipReason("tryLockBusy")
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }
        defer { renderLock.unlock() }
        applyPendingMetalConfigLocked()
        consumePendingSubtitleClearLocked()

        let sfCtrl = consumeSuperFrameControlFlags()
        if sfCtrl.teardown {
            superFrameEngine?.teardown()
            superFrameEngine = nil
            rifeState.teardown()
            recordSuperFrameBypassReason(.off)
            recordHistoryTextureBytes(0)
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }
        if sfCtrl.reset {
            superFrameEngine?.reset()
            rifeState.reset()
            sceneLuminanceAnalyzer?.reset(using: commandQueue)
            recordSuperFrameBypassReason(.buildingHistory)
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }
        guard sfCtrl.mode != .off,
              metalLayer.pixelFormat == .rgba16Float,
              let dev = device,
              let queue = commandQueue,
              let linearPipe = pipelineLinearP3,
              let engine = superFrameEngine,
              engine.hasValidPair,
              let prevRGBA = engine.previousFrameTexture,
              let currRGBA = engine.currentFrameTexture,
              let outRGBA = engine.synthesizedTexture else {
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        sizeLock.lock()
        let requestGenAtStart = _redrawRequestGeneration
        sizeLock.unlock()

        guard let drawable = metalLayer.nextDrawable() else {
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        let rifeEval = rifeState.evaluateAndPrepare(device: dev, width: currRGBA.width, height: currRGBA.height, mode: sfCtrl.mode)
        let colorState = snapshotColorPipelineState()
        var uniforms = self.lastColorUniforms
        uniforms.edr_headroom = currentEDRHeadroom
        let sar = Double(uniforms.ycc_offset.3 > 0.05 ? uniforms.ycc_offset.3 : 1.0)
        let scale = calculateScale(
            videoWidth: Double(currRGBA.width) * sar,
            videoHeight: Double(currRGBA.height),
            drawableWidth: drawable.texture.width,
            drawableHeight: drawable.texture.height
        )

        let itmDecision = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: colorState.override)
        let needsSDRSceneStats = (colorState.override.dynamicRangeBoost != .off
            || (colorState.override.colorMode == .bright && colorState.override.dynamicRange != .sdr))
        let useLiveStats = (needsSDRSceneStats
            && uniforms.transfer_fn == 0
            && uniforms.use_dovi_chain == 0
            && uniforms.edr_headroom > 1.05)
        let liveStatsBuf: MTLBuffer? = {
            guard useLiveStats,
                  let analyzer = sceneLuminanceAnalyzer,
                  analyzer.deviceRegistryID == dev.registryID,
                  analyzer.dispatchCount > 0 else {
                return nil
            }
            return analyzer.latestStatsBuffer
        }()

        // AI Super Frame (RIFE MPSGraph) execution path when compiled & ready.
        if #available(macOS 13.1, *), let rifeEngine = rifeEval.readyEngine {
            if alpha <= 0.01 || alpha >= 0.99 {
                guard let buffer = queue.makeCommandBuffer(),
                      encodeLinearP3PresentPass(
                        commandBuffer: buffer, drawable: drawable, linearPipe: linearPipe,
                        sourceTex: (alpha <= 0.01) ? prevRGBA : currRGBA, scale: scale, uniforms: &uniforms,
                        colorOverride: colorState.override, frameSeed: colorState.frameSeed, sceneStatsBuffer: liveStatsBuf
                      ) else {
                    return InterpolatedRenderResult(presented: false, synthesized: false)
                }
                finalizeSuperFrameTelemetry(
                    engine: engine, rifeEngine: rifeEngine, activeEngine: .aiRIFE,
                    modelCompiled: true, lastInferenceMs: rifeEngine.lastInferenceMs,
                    fallbackReason: nil, renderPath: "superframe-base+rife",
                    itmDecision: itmDecision, usedLuminanceAnalyzer: nil,
                    liveStatsBuf: liveStatsBuf, pendingSceneLuminance: .neutralFallback,
                    requestGenAtStart: requestGenAtStart
                )
                buffer.present(drawable); buffer.commit()
                return InterpolatedRenderResult(presented: true, synthesized: false)
            }

            let mpsCmdBuf = MPSCommandBuffer(from: queue)
            let ok = rifeEngine.encodeSynthesize(
                mpsCommandBuffer: mpsCmdBuf, prevRGBA: prevRGBA, currRGBA: currRGBA,
                outRGBA: outRGBA, prevPts: engine.prevFramePts, currPts: engine.currFramePts,
                alpha: alpha, mode: sfCtrl.mode, cutSnapAlpha: cutSnapAlpha
            )
            let finalCB = mpsCmdBuf.rootCommandBuffer
            let presentTex = ok ? outRGBA : ((alpha < cutSnapAlpha) ? prevRGBA : currRGBA)
            guard encodeLinearP3PresentPass(
                commandBuffer: finalCB, drawable: drawable, linearPipe: linearPipe,
                sourceTex: presentTex, scale: scale, uniforms: &uniforms,
                colorOverride: colorState.override, frameSeed: colorState.frameSeed, sceneStatsBuffer: liveStatsBuf
            ) else {
                mpsCmdBuf.commit()
                return InterpolatedRenderResult(presented: false, synthesized: false)
            }
            if ok { engine.recordExternalSynthesis(sceneCut: rifeEngine.lastWasSceneCut) }
            finalizeSuperFrameTelemetry(
                engine: engine, rifeEngine: rifeEngine,
                activeEngine: ok ? .aiRIFE : .opticalFlow,
                modelCompiled: true, lastInferenceMs: rifeEngine.lastInferenceMs,
                fallbackReason: ok ? nil : "encodeFailed",
                renderPath: ok ? "interpolated+rife" : "superframe-base",
                itmDecision: itmDecision, usedLuminanceAnalyzer: nil,
                liveStatsBuf: liveStatsBuf, pendingSceneLuminance: .neutralFallback,
                requestGenAtStart: requestGenAtStart
            )
            finalCB.present(drawable); mpsCmdBuf.commit()
            return InterpolatedRenderResult(presented: true, synthesized: ok)
        }

        // Optical Flow path (default or seamless fallback while RIFE compiles / unavailable).
        guard let buffer = queue.makeCommandBuffer(),
              let synthResult = engine.encodeSynthesize(commandBuffer: buffer, alpha: alpha, mode: sfCtrl.mode, cutSnapAlpha: cutSnapAlpha) else {
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        guard encodeLinearP3PresentPass(
            commandBuffer: buffer, drawable: drawable, linearPipe: linearPipe,
            sourceTex: synthResult.texture, scale: scale, uniforms: &uniforms,
            colorOverride: colorState.override, frameSeed: colorState.frameSeed, sceneStatsBuffer: liveStatsBuf
        ) else {
            engine.discardPendingTelemetry()
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        engine.commitPendingTelemetry()
        finalizeSuperFrameTelemetry(
            engine: engine, rifeEngine: nil, activeEngine: .opticalFlow,
            modelCompiled: rifeEval.modelCompiled, lastInferenceMs: 0,
            fallbackReason: rifeEval.fallbackReason,
            renderPath: synthResult.synthesized ? "interpolated" : "superframe-base",
            itmDecision: itmDecision, usedLuminanceAnalyzer: nil,
            liveStatsBuf: liveStatsBuf, pendingSceneLuminance: .neutralFallback,
            requestGenAtStart: requestGenAtStart
        )

        buffer.present(drawable); buffer.commit()
        return InterpolatedRenderResult(presented: true, synthesized: synthResult.synthesized)
    }

    /// Stage-1-only override for Super Frame history textures (`currRGBA`): preserves the
    /// user's `dynamicRange` target (`.auto`/`.dolbyVision`/`.hdr10`/`.sdr`) while keeping
    /// Stages 2-4 off so `fragment_linear_p3` applies Stages 2-4 cleanly once at present time.
    internal func superFrameHistoryColorOverride(from colorOverride: DKVideoColorOverride) -> DKVideoColorOverride {
        DKVideoColorOverride(
            dynamicRange: colorOverride.dynamicRange,
            dynamicRangeBoost: .off,
            colorMode: .original,
            textureMode: .off,
            textureStrength: .medium
        )
    }

    /// Ingests a bi-planar YCbCr source frame into `DKSuperFrameEngine`'s linear P3 history
    /// slot and encodes optical-flow analysis on `commandBuffer`.
    internal func encodeSuperFrameIngestBiPlanar(
        commandBuffer: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        yTex: MTLTexture,
        uvTex: MTLTexture,
        cleanW: Int,
        cleanH: Int,
        uMax: Float,
        vMax: Float,
        uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride,
        mode: DKSuperFrameMode,
        sourcePts: Double? = nil
    ) -> DKSuperFrameEngine? {
        guard mode != .off,
              let dev = device,
              DKSuperFrameCapability.isSupported(device: dev) else {
            return nil
        }
        if superFrameEngine == nil || superFrameEngine?.deviceRegistryID != dev.registryID {
            superFrameEngine = DKSuperFrameEngine(device: dev)
        }
        guard let engine = superFrameEngine,
              engine.ensureTargets(width: cleanW, height: cleanH, mode: mode) else {
            return nil
        }
        engine.advanceHistorySlot()
        guard let histTex = engine.currentFrameTexture else { return nil }

        guard encodeBiPlanarToTexture(
            commandBuffer: commandBuffer,
            pipeline: pipeline,
            targetTex: histTex,
            yTex: yTex,
            uvTex: uvTex,
            uMax: uMax,
            vMax: vMax,
            uniforms: &uniforms,
            colorOverride: colorOverride
        ) else {
            return nil
        }

        engine.markCurrentFrameValid(pts: sourcePts)
        let rifeEval = rifeState.evaluateAndPrepare(device: dev, width: cleanW, height: cleanH, mode: mode)
        if rifeEval.readyEngine == nil {
            engine.encodeFlowAnalysis(commandBuffer: commandBuffer, mode: mode)
        }
        return engine
    }

    /// Ingests a 32-bit BGRA source frame into `DKSuperFrameEngine`'s linear P3 history
    /// slot (converting sRGB BGRA -> linear P3 once) and encodes optical-flow analysis.
    internal func encodeSuperFrameIngestBGRA(
        commandBuffer: MTLCommandBuffer,
        bgraPipeline: MTLRenderPipelineState,
        bgraTex: MTLTexture,
        width: Int,
        height: Int,
        uniforms: DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride,
        mode: DKSuperFrameMode,
        sourcePts: Double? = nil
    ) -> DKSuperFrameEngine? {
        guard mode != .off,
              let dev = device,
              DKSuperFrameCapability.isSupported(device: dev) else {
            return nil
        }
        if superFrameEngine == nil || superFrameEngine?.deviceRegistryID != dev.registryID {
            superFrameEngine = DKSuperFrameEngine(device: dev)
        }
        guard let engine = superFrameEngine,
              engine.ensureTargets(width: width, height: height, mode: mode) else {
            return nil
        }
        engine.advanceHistorySlot()
        guard let histTex = engine.currentFrameTexture else { return nil }

        guard encodeBGRAToTexture(
            commandBuffer: commandBuffer,
            bgraPipeline: bgraPipeline,
            targetTex: histTex,
            bgraTex: bgraTex,
            uniforms: uniforms,
            colorOverride: colorOverride
        ) else {
            return nil
        }

        engine.markCurrentFrameValid(pts: sourcePts)
        let rifeEval = rifeState.evaluateAndPrepare(device: dev, width: width, height: height, mode: mode)
        if rifeEval.readyEngine == nil {
            engine.encodeFlowAnalysis(commandBuffer: commandBuffer, mode: mode)
        }
        return engine
    }

    /// Ingests a lookahead unique-content pair `(startFrame @ startPts, target @ target.pts)`
    /// into `DKSuperFrameEngine` on a single command buffer. In steady state, `startFrame` is
    /// already in `currRGBA` from the previous span, so it promotes to `prevRGBA` via O(1)
    /// slot swap with zero re-upload and only uploads `target` + runs optical flow once.
    internal func encodeSuperFrameLookaheadPair(
        commandBuffer: MTLCommandBuffer,
        cache: CVMetalTextureCache,
        startPixelBuffer: CVPixelBuffer,
        startPts: Double?,
        startUniforms: DKGpuColorUniforms,
        target: DKSuperFrameLookaheadTarget,
        width: Int,
        height: Int,
        colorOverride: DKVideoColorOverride,
        mode: DKSuperFrameMode
    ) -> DKSuperFrameEngine? {
        guard mode != .off,
              let dev = device,
              DKSuperFrameCapability.isSupported(device: dev) else {
            return nil
        }
        if superFrameEngine == nil || superFrameEngine?.deviceRegistryID != dev.registryID {
            superFrameEngine = DKSuperFrameEngine(device: dev)
        }
        guard let engine = superFrameEngine,
              engine.ensureTargets(width: width, height: height, mode: mode) else {
            return nil
        }

        let reuseCurrAsPrev = startPts.map { engine.hasCurrentFrame(atPts: $0) } ?? false
        if reuseCurrAsPrev {
            engine.advanceHistorySlot()
        } else {
            // Cold start / post-seek / post-static-hold: seed `currRGBA` + feature pyramid
            // with `startPixelBuffer`, then swap it into `prevRGBA` before uploading `target`.
            guard let seedTex = engine.currentFrameTexture else { return nil }
            var startU = startUniforms
            startU.edr_headroom = currentEDRHeadroom
            guard encodePixelBufferToHistoryTexture(
                commandBuffer: commandBuffer,
                cache: cache,
                pixelBuffer: startPixelBuffer,
                targetTex: seedTex,
                uniforms: &startU,
                colorOverride: colorOverride
            ) else {
                return nil
            }
            engine.markCurrentFrameValid(pts: startPts)
            engine.encodeFeatureExtractionOnly(commandBuffer: commandBuffer)
            engine.advanceHistorySlot()
        }

        guard let currTex = engine.currentFrameTexture else { return nil }
        var targetU = target.colorUniforms
        targetU.edr_headroom = currentEDRHeadroom
        guard encodePixelBufferToHistoryTexture(
            commandBuffer: commandBuffer,
            cache: cache,
            pixelBuffer: target.pixelBuffer,
            targetTex: currTex,
            uniforms: &targetU,
            colorOverride: colorOverride
        ) else {
            return nil
        }

        engine.markCurrentFrameValid(pts: target.pts)
        let rifeEval = rifeState.evaluateAndPrepare(device: dev, width: width, height: height, mode: mode)
        if rifeEval.readyEngine == nil {
            engine.encodeFlowAnalysis(commandBuffer: commandBuffer, mode: mode)
        }
        return engine
    }

    private func encodePixelBufferToHistoryTexture(
        commandBuffer: MTLCommandBuffer,
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        targetTex: MTLTexture,
        uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride
    ) -> Bool {
        let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        if planeCount == 2 {
            guard let pipeline = pipelineVideoMaster else { return false }
            let is10Bit = DKMetalLayerView.isTenBitBiPlanar(pf)
            if is10Bit && uniforms.bit_depth < 10 { uniforms.bit_depth = 10 }
            else if !is10Bit { uniforms.bit_depth = 8 }
            let widthY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let heightY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let widthUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let heightUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let cleanW = CVPixelBufferGetWidth(pixelBuffer)
            let cleanH = CVPixelBufferGetHeight(pixelBuffer)
            let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
            var yRef: CVMetalTexture?
            var uvRef: CVMetalTexture?
            let sY = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, yFmt, widthY, heightY, 0, &yRef)
            let sUV = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, uvFmt, widthUV, heightUV, 1, &uvRef)
            guard sY == kCVReturnSuccess, sUV == kCVReturnSuccess,
                  let yTex = yRef.flatMap({ CVMetalTextureGetTexture($0) }),
                  let uvTex = uvRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
                return false
            }
            let uMax = widthY > 0 ? min(1.0, Float(cleanW) / Float(widthY)) : 1.0
            let vMax = heightY > 0 ? min(1.0, Float(cleanH) / Float(heightY)) : 1.0
            return encodeBiPlanarToTexture(
                commandBuffer: commandBuffer,
                pipeline: pipeline,
                targetTex: targetTex,
                yTex: yTex,
                uvTex: uvTex,
                uMax: uMax,
                vMax: vMax,
                uniforms: &uniforms,
                colorOverride: colorOverride
            )
        } else {
            guard let bgraPipe = pipelineBGRA else { return false }
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            var ref: CVMetalTexture?
            let s = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &ref)
            guard s == kCVReturnSuccess, let bgraTex = ref.flatMap({ CVMetalTextureGetTexture($0) }) else {
                return false
            }
            return encodeBGRAToTexture(
                commandBuffer: commandBuffer,
                bgraPipeline: bgraPipe,
                targetTex: targetTex,
                bgraTex: bgraTex,
                uniforms: uniforms,
                colorOverride: colorOverride
            )
        }
    }

    internal func encodeBiPlanarToTexture(
        commandBuffer: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        targetTex: MTLTexture,
        yTex: MTLTexture,
        uvTex: MTLTexture,
        uMax: Float,
        vMax: Float,
        uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride
    ) -> Bool {
        let histPass = MTLRenderPassDescriptor()
        histPass.colorAttachments[0].texture = targetTex
        histPass.colorAttachments[0].loadAction = .dontCare
        histPass.colorAttachments[0].storeAction = .store
        guard let hEnc = commandBuffer.makeRenderCommandEncoder(descriptor: histPass) else { return false }
        var hvu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, uMax, vMax))
        var htm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: superFrameHistoryColorOverride(from: colorOverride),
            viewportSize: SIMD2<Float>(Float(targetTex.width), Float(targetTex.height)),
            frameSeed: 0
        )
        var neutral = DKSceneLuminanceStats()
        hEnc.setRenderPipelineState(pipeline)
        hEnc.setVertexBytes(&hvu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        hEnc.setFragmentTexture(yTex, index: 0)
        hEnc.setFragmentTexture(uvTex, index: 1)
        hEnc.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        hEnc.setFragmentBytes(&htm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        hEnc.setFragmentBytes(&neutral, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        hEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        hEnc.endEncoding()
        return true
    }

    internal func encodeBGRAToTexture(
        commandBuffer: MTLCommandBuffer,
        bgraPipeline: MTLRenderPipelineState,
        targetTex: MTLTexture,
        bgraTex: MTLTexture,
        uniforms: DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride
    ) -> Bool {
        let histPass = MTLRenderPassDescriptor()
        histPass.colorAttachments[0].texture = targetTex
        histPass.colorAttachments[0].loadAction = .dontCare
        histPass.colorAttachments[0].storeAction = .store
        guard let hEnc = commandBuffer.makeRenderCommandEncoder(descriptor: histPass) else { return false }
        var hvu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var htm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: superFrameHistoryColorOverride(from: colorOverride),
            viewportSize: SIMD2<Float>(Float(targetTex.width), Float(targetTex.height)),
            frameSeed: 0
        )
        var neutral = DKSceneLuminanceStats()
        hEnc.setRenderPipelineState(bgraPipeline)
        hEnc.setVertexBytes(&hvu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        hEnc.setFragmentTexture(bgraTex, index: 0)
        hEnc.setFragmentBytes(&htm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        hEnc.setFragmentBytes(&neutral, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        hEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        hEnc.endEncoding()
        return true
    }

    /// Shared render pass presenting an already-linear Display P3 RGBA16F texture (either
    /// `synthRGBA` or `prevRGBA`/`currRGBA`) with full Stages 2-4 color parity and subtitles.
    internal func encodeLinearP3PresentPass(
        commandBuffer: MTLCommandBuffer,
        drawable: CAMetalDrawable,
        linearPipe: MTLRenderPipelineState,
        sourceTex: MTLTexture,
        scale: SIMD2<Float>,
        uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride,
        frameSeed: UInt32,
        sceneStatsBuffer: MTLBuffer?,
        allowSuperResolution: Bool = true
    ) -> Bool {
        let presentTex = allowSuperResolution
            ? applySuperResolutionOnLinearTexture(
                commandBuffer: commandBuffer,
                sourceTex: sourceTex,
                scale: scale,
                drawableWidth: drawable.texture.width,
                drawableHeight: drawable.texture.height
            )
            : sourceTex

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return false
        }

        let viewportSize = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        var vu = DKVertexUniforms(scale: scale, uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: colorOverride,
            viewportSize: viewportSize,
            frameSeed: frameSeed
        )
        var neutralStats = DKSceneLuminanceStats()

        encoder.setRenderPipelineState(linearPipe)
        encoder.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(presentTex, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        if let statsBuf = sceneStatsBuffer {
            encoder.setFragmentBuffer(statsBuf, offset: 0, index: 2)
        } else {
            encoder.setFragmentBytes(&neutralStats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encodeSubtitleOverlayIfNeeded(
            encoder: encoder,
            scale: scale,
            edrHeadroom: uniforms.edr_headroom,
            transferFn: uniforms.transfer_fn
        )
        encoder.endEncoding()
        return true
    }

    /// Attempts to synthesize and present a monotonic Super Frame directly on the source-frame
    /// command buffer right after ingest + flow analysis. Returns `nil` when caller should
    /// fall back to direct source-frame rendering (not locked yet, no valid pair, or pipeline missing).
    internal func tryPresentSynthesizedOnSourceBuffer(
        commandBuffer: MTLCommandBuffer,
        drawable: CAMetalDrawable,
        cache: CVMetalTextureCache,
        engine: DKSuperFrameEngine?,
        synthesisAlpha: Float?,
        cutSnapAlpha: Float = 0.5,
        superFrameMode: DKSuperFrameMode,
        scale: SIMD2<Float>,
        uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride,
        frameSeed: UInt32,
        itmDecision: (active: Bool, bypassReason: DKITMBypassReason?),
        usedLuminanceAnalyzer: DKSceneLuminanceAnalyzer?,
        sceneStatsBuffer: MTLBuffer?,
        pendingSceneLuminance: DKSceneLuminanceTelemetry,
        pathPrefix: String
    ) -> (rendered: Bool, synthesized: Bool)? {
        guard let alpha = synthesisAlpha,
              let engine,
              engine.hasValidPair,
              let linearPipe = pipelineLinearP3,
              let prevRGBA = engine.previousFrameTexture,
              let currRGBA = engine.currentFrameTexture,
              let outRGBA = engine.synthesizedTexture else {
            return nil
        }

        let rifeEval = rifeState.evaluateAndPrepare(device: device, width: currRGBA.width, height: currRGBA.height, mode: superFrameMode)

        if #available(macOS 13.1, *), let rifeEngine = rifeEval.readyEngine {
            if alpha <= 0.01 || alpha >= 0.99 {
                guard encodeLinearP3PresentPass(
                    commandBuffer: commandBuffer, drawable: drawable, linearPipe: linearPipe,
                    sourceTex: (alpha <= 0.01) ? prevRGBA : currRGBA, scale: scale, uniforms: &uniforms,
                    colorOverride: colorOverride, frameSeed: frameSeed, sceneStatsBuffer: sceneStatsBuffer
                ) else {
                    setRenderSkipReason("cmdBufFail"); usedLuminanceAnalyzer?.discardPendingDispatch(); engine.discardPendingTelemetry()
                    return (false, false)
                }
                engine.commitPendingTelemetry()
                finalizeSuperFrameTelemetry(
                    engine: engine, rifeEngine: rifeEngine, activeEngine: .aiRIFE,
                    modelCompiled: true, lastInferenceMs: rifeEngine.lastInferenceMs,
                    fallbackReason: nil, renderPath: "\(pathPrefix)+sfbase+rife",
                    itmDecision: itmDecision, usedLuminanceAnalyzer: usedLuminanceAnalyzer,
                    liveStatsBuf: nil, pendingSceneLuminance: pendingSceneLuminance, requestGenAtStart: nil
                )
                commandBuffer.present(drawable); commandBuffer.commit(); CVMetalTextureCacheFlush(cache, 0)
                return (true, false)
            }

            let mpsCmdBuf = MPSCommandBuffer(commandBuffer: commandBuffer)
            let ok = rifeEngine.encodeSynthesize(
                mpsCommandBuffer: mpsCmdBuf, prevRGBA: prevRGBA, currRGBA: currRGBA,
                outRGBA: outRGBA, prevPts: engine.prevFramePts, currPts: engine.currFramePts,
                alpha: alpha, mode: superFrameMode, cutSnapAlpha: cutSnapAlpha
            )
            let finalCB = mpsCmdBuf.rootCommandBuffer
            guard encodeLinearP3PresentPass(
                commandBuffer: finalCB, drawable: drawable, linearPipe: linearPipe,
                sourceTex: ok ? outRGBA : ((alpha < cutSnapAlpha) ? prevRGBA : currRGBA),
                scale: scale, uniforms: &uniforms, colorOverride: colorOverride,
                frameSeed: frameSeed, sceneStatsBuffer: sceneStatsBuffer
            ) else {
                setRenderSkipReason("cmdBufFail"); usedLuminanceAnalyzer?.discardPendingDispatch(); engine.discardPendingTelemetry(); mpsCmdBuf.commit()
                return (false, false)
            }
            engine.commitPendingTelemetry()
            if ok { engine.recordExternalSynthesis(sceneCut: rifeEngine.lastWasSceneCut) }
            finalizeSuperFrameTelemetry(
                engine: engine, rifeEngine: rifeEngine,
                activeEngine: ok ? .aiRIFE : .opticalFlow,
                modelCompiled: true, lastInferenceMs: rifeEngine.lastInferenceMs,
                fallbackReason: ok ? nil : "encodeFailed",
                renderPath: ok ? "\(pathPrefix)+rife" : "\(pathPrefix)+sfbase",
                itmDecision: itmDecision, usedLuminanceAnalyzer: usedLuminanceAnalyzer,
                liveStatsBuf: nil, pendingSceneLuminance: pendingSceneLuminance, requestGenAtStart: nil
            )
            finalCB.present(drawable); mpsCmdBuf.commit(); CVMetalTextureCacheFlush(cache, 0)
            return (true, ok)
        }

        guard let synthRes = engine.encodeSynthesize(commandBuffer: commandBuffer, alpha: alpha, mode: superFrameMode, cutSnapAlpha: cutSnapAlpha) else {
            return nil
        }

        guard encodeLinearP3PresentPass(
            commandBuffer: commandBuffer, drawable: drawable, linearPipe: linearPipe,
            sourceTex: synthRes.texture, scale: scale, uniforms: &uniforms,
            colorOverride: colorOverride, frameSeed: frameSeed, sceneStatsBuffer: sceneStatsBuffer
        ) else {
            setRenderSkipReason("cmdBufFail"); usedLuminanceAnalyzer?.discardPendingDispatch(); engine.discardPendingTelemetry()
            return (false, false)
        }

        engine.commitPendingTelemetry()
        finalizeSuperFrameTelemetry(
            engine: engine, rifeEngine: nil, activeEngine: .opticalFlow,
            modelCompiled: rifeEval.modelCompiled, lastInferenceMs: 0,
            fallbackReason: rifeEval.fallbackReason,
            renderPath: synthRes.synthesized ? "\(pathPrefix)+mcfi" : "\(pathPrefix)+sfbase",
            itmDecision: itmDecision, usedLuminanceAnalyzer: usedLuminanceAnalyzer,
            liveStatsBuf: nil, pendingSceneLuminance: pendingSceneLuminance, requestGenAtStart: nil
        )
        commandBuffer.present(drawable); commandBuffer.commit(); CVMetalTextureCacheFlush(cache, 0)
        return (true, synthRes.synthesized)
    }

    private func finalizeSuperFrameTelemetry(
        engine: DKSuperFrameEngine,
        rifeEngine: DKRIFEEngine?,
        activeEngine: DKSuperFrameEngineKind,
        modelCompiled: Bool,
        lastInferenceMs: Double,
        fallbackReason: String?,
        renderPath: String,
        itmDecision: (active: Bool, bypassReason: DKITMBypassReason?),
        usedLuminanceAnalyzer: DKSceneLuminanceAnalyzer?,
        liveStatsBuf: MTLBuffer?,
        pendingSceneLuminance: DKSceneLuminanceTelemetry,
        requestGenAtStart: UInt64?
    ) {
        recordITMTelemetry(active: itmDecision.active, bypassReason: itmDecision.bypassReason)
        if let analyzer = usedLuminanceAnalyzer {
            analyzer.commitPendingDispatch()
            recordSceneLuminanceTelemetry(pendingSceneLuminance)
        } else if let analyzer = sceneLuminanceAnalyzer, liveStatsBuf != nil {
            let readback = analyzer.hudReadback()
            let lum: DKSceneLuminanceTelemetry = readback.map {
                .live(logAvg: $0.emaKey, peak: $0.emaPeak, dispatchCount: analyzer.dispatchCount)
            } ?? .livePendingReadback(dispatchCount: analyzer.dispatchCount)
            recordSceneLuminanceTelemetry(lum)
        } else {
            recordSceneLuminanceTelemetry(.neutralFallback)
        }
        recordSuperFrameBypassReason(nil)
        recordHistoryTextureBytes(engine.allocatedHistoryBytes + (rifeEngine?.allocatedBufferBytes ?? 0))
        recordSuperFrameCounters(
            flowDispatchCount: engine.flowDispatchCount, synthFrameCount: engine.synthFrameCount,
            sourceFrameCount: engine.sourceFrameCount, sceneCutCount: engine.sceneCutCount, hasValidPair: engine.hasValidPair
        )
        rifeState.recordTelemetry(activeEngine: activeEngine, modelCompiled: modelCompiled, lastInferenceMs: lastInferenceMs, fallbackReason: fallbackReason)
        recordRenderPath(renderPath)
        if let gen = requestGenAtStart {
            sizeLock.lock()
            _renderedRedrawGeneration = gen
            sizeLock.unlock()
        }
    }
}
