import AppKit
import Metal
import simd
import DonbyKernelC

// MARK: - Super Frame (MCFI) Ingest, Synthesis & Linear Display P3 Presentation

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
    public func renderInterpolatedFrame(alpha: Float) -> InterpolatedRenderResult {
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
            recordSuperFrameBypassReason(.off)
            recordHistoryTextureBytes(0)
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }
        if sfCtrl.reset {
            superFrameEngine?.reset()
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
              engine.hasValidPair else {
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        sizeLock.lock()
        let requestGenAtStart = _redrawRequestGeneration
        sizeLock.unlock()

        guard let drawable = metalLayer.nextDrawable(),
              let buffer = queue.makeCommandBuffer(),
              let synthResult = engine.encodeSynthesize(commandBuffer: buffer, alpha: alpha, mode: sfCtrl.mode) else {
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        let synthTex = synthResult.texture
        let colorState = snapshotColorPipelineState()
        var uniforms = self.lastColorUniforms
        uniforms.edr_headroom = currentEDRHeadroom
        let sar = Double(uniforms.ycc_offset.3 > 0.05 ? uniforms.ycc_offset.3 : 1.0)
        let scale = calculateScale(
            videoWidth: Double(synthTex.width) * sar,
            videoHeight: Double(synthTex.height),
            drawableWidth: drawable.texture.width,
            drawableHeight: drawable.texture.height
        )

        let itmDecision = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: colorState.override)
        let useLiveStats = (colorState.override.dynamicRangeBoost != .off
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

        guard encodeLinearP3PresentPass(
            commandBuffer: buffer,
            drawable: drawable,
            linearPipe: linearPipe,
            sourceTex: synthTex,
            scale: scale,
            uniforms: &uniforms,
            colorOverride: colorState.override,
            frameSeed: colorState.frameSeed,
            sceneStatsBuffer: liveStatsBuf
        ) else {
            engine.discardPendingTelemetry()
            return InterpolatedRenderResult(presented: false, synthesized: false)
        }

        engine.commitPendingTelemetry()
        recordITMTelemetry(active: itmDecision.active, bypassReason: itmDecision.bypassReason)
        if let analyzer = sceneLuminanceAnalyzer, liveStatsBuf != nil {
            let readback = analyzer.hudReadback()
            let lumTelemetry: DKSceneLuminanceTelemetry = readback.map {
                .live(logAvg: $0.emaKey, peak: $0.emaPeak, dispatchCount: analyzer.dispatchCount)
            } ?? .livePendingReadback(dispatchCount: analyzer.dispatchCount)
            recordSceneLuminanceTelemetry(lumTelemetry)
        } else {
            recordSceneLuminanceTelemetry(.neutralFallback)
        }
        recordSuperFrameBypassReason(nil)
        recordHistoryTextureBytes(engine.allocatedHistoryBytes)
        recordRenderPath(synthResult.synthesized ? "interpolated" : "superframe-base")
        recordSuperFrameCounters(
            flowDispatchCount: engine.flowDispatchCount,
            synthFrameCount: engine.synthFrameCount,
            sourceFrameCount: engine.sourceFrameCount,
            sceneCutCount: engine.sceneCutCount,
            hasValidPair: engine.hasValidPair
        )

        buffer.present(drawable)
        buffer.commit()

        sizeLock.lock()
        _renderedRedrawGeneration = requestGenAtStart
        sizeLock.unlock()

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
              engine.ensureTargets(width: cleanW, height: cleanH, mode: mode) else {
            return nil
        }
        engine.advanceHistorySlot()
        guard let histTex = engine.currentFrameTexture else { return nil }

        let histPass = MTLRenderPassDescriptor()
        histPass.colorAttachments[0].texture = histTex
        histPass.colorAttachments[0].loadAction = .dontCare
        histPass.colorAttachments[0].storeAction = .store
        guard let hEnc = commandBuffer.makeRenderCommandEncoder(descriptor: histPass) else {
            return nil
        }
        var hvu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, uMax, vMax))
        var htm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: superFrameHistoryColorOverride(from: colorOverride),
            viewportSize: SIMD2<Float>(Float(histTex.width), Float(histTex.height)),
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

        engine.markCurrentFrameValid()
        engine.encodeFlowAnalysis(commandBuffer: commandBuffer, mode: mode)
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
        engine.advanceHistorySlot()
        guard let histTex = engine.currentFrameTexture else { return nil }

        let histPass = MTLRenderPassDescriptor()
        histPass.colorAttachments[0].texture = histTex
        histPass.colorAttachments[0].loadAction = .dontCare
        histPass.colorAttachments[0].storeAction = .store
        guard let hEnc = commandBuffer.makeRenderCommandEncoder(descriptor: histPass) else {
            return nil
        }
        var hvu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var htm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: superFrameHistoryColorOverride(from: colorOverride),
            viewportSize: SIMD2<Float>(Float(histTex.width), Float(histTex.height)),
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

        engine.markCurrentFrameValid()
        engine.encodeFlowAnalysis(commandBuffer: commandBuffer, mode: mode)
        return engine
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
        sceneStatsBuffer: MTLBuffer?
    ) -> Bool {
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
        encoder.setFragmentTexture(sourceTex, index: 0)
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
              let synthRes = engine.encodeSynthesize(commandBuffer: commandBuffer, alpha: alpha, mode: superFrameMode) else {
            return nil
        }

        guard encodeLinearP3PresentPass(
            commandBuffer: commandBuffer,
            drawable: drawable,
            linearPipe: linearPipe,
            sourceTex: synthRes.texture,
            scale: scale,
            uniforms: &uniforms,
            colorOverride: colorOverride,
            frameSeed: frameSeed,
            sceneStatsBuffer: sceneStatsBuffer
        ) else {
            setRenderSkipReason("cmdBufFail")
            usedLuminanceAnalyzer?.discardPendingDispatch()
            engine.discardPendingTelemetry()
            return (false, false)
        }

        recordITMTelemetry(active: itmDecision.active, bypassReason: itmDecision.bypassReason)
        if let analyzer = usedLuminanceAnalyzer {
            analyzer.commitPendingDispatch()
            recordSceneLuminanceTelemetry(pendingSceneLuminance)
        } else {
            recordSceneLuminanceTelemetry(.neutralFallback)
        }
        engine.commitPendingTelemetry()
        recordSuperFrameBypassReason(nil)
        recordHistoryTextureBytes(engine.allocatedHistoryBytes)
        recordSuperFrameCounters(
            flowDispatchCount: engine.flowDispatchCount,
            synthFrameCount: engine.synthFrameCount,
            sourceFrameCount: engine.sourceFrameCount,
            sceneCutCount: engine.sceneCutCount,
            hasValidPair: engine.hasValidPair
        )
        recordRenderPath(synthRes.synthesized ? "\(pathPrefix)+mcfi" : "\(pathPrefix)+sfbase")
        commandBuffer.present(drawable)
        commandBuffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return (true, synthRes.synthesized)
    }
}
