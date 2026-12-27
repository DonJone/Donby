import AppKit
import MetalKit
import CoreVideo
import CoreGraphics
import DonbyKernelC

// MARK: - Onscreen Rendering, Subtitle Texture Ring & Offscreen Snapshot Context

extension DKMetalLayerView {
    internal func consumePendingSubtitleClearLocked() {
        sizeLock.lock()
        let shouldClear = _pendingSubtitleClear
        _pendingSubtitleClear = false
        sizeLock.unlock()
        if shouldClear {
            hasActiveSubtitle = false
            subtitleTexture = nil
        }
    }

    public func updateSubtitleOverlay(rgbaPtr: UnsafePointer<UInt8>?, width: Int, height: Int) {
        guard let ptr = rgbaPtr, width > 0, height > 0 else {
            sizeLock.lock()
            _pendingSubtitleClear = true
            _redrawRequestGeneration &+= 1
            sizeLock.unlock()
            if renderLock.try() {
                consumePendingSubtitleClearLocked()
                renderLock.unlock()
            }
            return
        }

        renderLock.lock()
        defer { renderLock.unlock() }
        applyPendingMetalConfigLocked()

        sizeLock.lock()
        _pendingSubtitleClear = false
        sizeLock.unlock()

        guard let dev = device else {
            hasActiveSubtitle = false
            return
        }

        if subtitleTexWidth != width || subtitleTexHeight != height {
            subtitleTextures = [nil, nil, nil]
            subtitleTexture = nil
            subtitleTextureWriteIdx = 0
            subtitleTexWidth = width
            subtitleTexHeight = height
        }

        // Rotate across a 3-slot MTLTexture ring so CPU replace(region:) NEVER overwrites a texture still read by an in-flight GPU frame!
        let slot = subtitleTextureWriteIdx
        subtitleTextureWriteIdx = (slot + 1) % 3
        if subtitleTextures[slot] == nil {
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            texDesc.usage = [.shaderRead]
            texDesc.storageMode = dev.hasUnifiedMemory ? .shared : .managed
            subtitleTextures[slot] = dev.makeTexture(descriptor: texDesc)
        }

        if let tex = subtitleTextures[slot] {
            let region = MTLRegionMake2D(0, 0, width, height)
            tex.replace(region: region, mipmapLevel: 0, withBytes: ptr, bytesPerRow: width * 4)
            subtitleTexture = tex
            hasActiveSubtitle = true
        }
    }

    private func submitClearBlackPassLocked() {
        guard let queue = commandQueue,
              let drawable = metalLayer.nextDrawable() else { return }
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        if let buffer = queue.makeCommandBuffer(),
           let encoder = buffer.makeRenderCommandEncoder(descriptor: passDesc) {
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }
    }

    public func clearDisplayedFrame() {
        snapshotLock.lock()
        snapshotPixelBuffer = nil
        snapshotLock.unlock()

        sizeLock.lock()
        _pendingClearFrame = true
        _pendingSubtitleClear = true
        _clearEpoch &+= 1
        let epoch = _clearEpoch
        _renderedRedrawGeneration = _redrawRequestGeneration
        sizeLock.unlock()

        metalWorkQueue.async { [weak self] in
            guard let self else { return }
            self.renderLock.lock()
            defer { self.renderLock.unlock() }

            self.sizeLock.lock()
            let stillPending = (self._clearEpoch == epoch && self._pendingClearFrame)
            if stillPending {
                self._pendingClearFrame = false
                self._pendingSubtitleClear = false
            }
            let drawableSize = self.cachedDrawableSize
            self.sizeLock.unlock()

            guard stillPending else { return }

            self.applyPendingMetalConfigLocked()
            self.lastPixelBuffer = nil
            self.hasActiveSubtitle = false
            self.subtitleTexture = nil
            self.subtitleTextures = [nil, nil, nil]
            self.subtitleTexWidth = 0
            self.subtitleTexHeight = 0
            self.superFrameEngine?.teardown()
            self.superFrameEngine = nil
            self.rifeState.reset()
            self.superResolutionState.teardown()
            self.sceneLuminanceAnalyzer?.reset(using: self.commandQueue)
            if let cache = self.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
            DKMetalLayerView.releaseOffscreenStagingIfIdle()

            if drawableSize.width > 0, drawableSize.height > 0 {
                self.submitClearBlackPassLocked()
            }
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    public func releasePlaybackResourcesOnExit() {
        snapshotLock.lock()
        snapshotPixelBuffer = nil
        snapshotLock.unlock()

        let shrinkLayer: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.liveResizeWorkItem?.cancel()
            self.liveResizeWorkItem = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.metalLayer.drawableSize = CGSize(width: 1, height: 1)
            CATransaction.commit()
            self.sizeLock.lock()
            self.cachedDrawableSize = .zero
            self.sizeLock.unlock()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { shrinkLayer() }
        } else {
            DispatchQueue.main.async { shrinkLayer() }
        }

        let capturedRifeState = self.rifeState
        metalWorkQueue.async { [weak self] in
            guard let self else { capturedRifeState.teardown(); return }
            self.renderLock.lock()
            self.lastPixelBuffer = nil
            self.hasActiveSubtitle = false
            self.subtitleTexture = nil
            self.subtitleTextures = [nil, nil, nil]
            self.subtitleTexWidth = 0
            self.subtitleTexHeight = 0
            self.superFrameEngine?.teardown()
            self.superFrameEngine = nil
            self.rifeState.teardown()
            self.superResolutionState.teardown()
            self.sceneLuminanceAnalyzer?.teardown()
            self.sceneLuminanceAnalyzer = nil
            if let cache = self.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
            self.submitClearBlackPassLocked()
            self.renderLock.unlock()

            DKMetalLayerView.releaseOffscreenStagingIfIdle()
            malloc_zone_pressure_relief(nil, 0)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.30) {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    public func renderLastPixelBuffer() {
        guard renderLock.try() else { return }
        defer { renderLock.unlock() }
        applyPendingMetalConfigLocked()
        consumePendingSubtitleClearLocked()
        guard let pixbuf = lastPixelBuffer else { return }
        _ = renderLocked(pixbuf, colorUniforms: lastColorUniforms, isNewFrame: false, superFrame: DKSuperFrameRenderRequest(shouldIngest: false))
    }

    internal func calculateScale(
        videoWidth: Double,
        videoHeight: Double,
        drawableWidth: Int,
        drawableHeight: Int
    ) -> SIMD2<Float> {
        var viewWidth = Double(drawableWidth)
        var viewHeight = Double(drawableHeight)

        if viewWidth <= 0 || viewHeight <= 0 {
            sizeLock.lock()
            viewWidth = Double(cachedDrawableSize.width)
            viewHeight = Double(cachedDrawableSize.height)
            sizeLock.unlock()
        }

        if viewWidth <= 0 || viewHeight <= 0 {
            viewWidth = Double(bounds.width)
            viewHeight = Double(bounds.height)
        }

        guard viewWidth > 0, viewHeight > 0, videoWidth > 0, videoHeight > 0 else {
            return SIMD2<Float>(1.0, 1.0)
        }

        let viewAspect = Float(viewWidth / viewHeight)
        let videoAspect = Float(videoWidth / videoHeight)

        if videoAspect > viewAspect {
            // Video is wider than the viewport -> Letterbox (black bars top & bottom)
            return SIMD2<Float>(1.0, max(0.01, viewAspect / videoAspect))
        } else {
            // Video is taller than the viewport -> Pillarbox (black bars left & right)
            return SIMD2<Float>(max(0.01, videoAspect / viewAspect), 1.0)
        }
    }

    internal func setRenderSkipReason(_ reason: String) {
        sizeLock.lock()
        _lastRenderSkipReason = reason
        sizeLock.unlock()
    }

    private func pixelFormatStr(_ pf: OSType) -> String {
        String(format: "0x%08x", pf)
    }

    @discardableResult
    public func renderPixelBuffer(_ pixelBuffer: CVPixelBuffer,
                                  colorUniforms: DKGpuColorUniforms? = nil,
                                  isNewFrame: Bool = true) -> Bool {
        renderFrame(
            pixelBuffer,
            colorUniforms: colorUniforms,
            isNewFrame: isNewFrame,
            superFrame: DKSuperFrameRenderRequest(shouldIngest: isNewFrame)
        ).rendered
    }

    internal func renderFrame(
        _ pixelBuffer: CVPixelBuffer,
        colorUniforms: DKGpuColorUniforms? = nil,
        isNewFrame: Bool = true,
        superFrame: DKSuperFrameRenderRequest = DKSuperFrameRenderRequest()
    ) -> (rendered: Bool, synthesized: Bool) {
        guard renderLock.try() else {
            setRenderSkipReason("tryLockBusy")
            return (false, false)
        }
        defer { renderLock.unlock() }
        return renderLocked(pixelBuffer, colorUniforms: colorUniforms, isNewFrame: isNewFrame, superFrame: superFrame)
    }

    nonisolated static func isTenBitBiPlanar(_ pf: OSType) -> Bool {
        pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
        pf == 0x78343230 || // 'x420'
        pf == 0x78663230 || // 'xf20'
        pf == 0x70303130 || // 'p010'
        pf == 0x73343230    // 's420'
    }

    private func renderLocked(
        _ pixelBuffer: CVPixelBuffer,
        colorUniforms: DKGpuColorUniforms?,
        isNewFrame: Bool = true,
        superFrame: DKSuperFrameRenderRequest = DKSuperFrameRenderRequest()
    ) -> (rendered: Bool, synthesized: Bool) {
        applyPendingMetalConfigLocked()
        consumePendingSubtitleClearLocked()

        let sfCtrl = consumeSuperFrameControlFlags()
        if sfCtrl.teardown {
            superFrameEngine?.teardown()
            superFrameEngine = nil
            rifeState.teardown()
        } else if sfCtrl.reset {
            superFrameEngine?.reset()
            rifeState.reset()
            sceneLuminanceAnalyzer?.reset(using: commandQueue)
        }
        let activeSuperFrameMode: DKSuperFrameMode = (superFrame.shouldIngest && sfCtrl.mode != .off && metalLayer.pixelFormat == .rgba16Float) ? sfCtrl.mode : .off
        var effectiveSF = superFrame
        if activeSuperFrameMode == .off { effectiveSF.synthesisAlpha = nil }

        sizeLock.lock()
        let drawableSize = cachedDrawableSize
        let requestGenAtStart = _redrawRequestGeneration
        let entryClearEpoch = _clearEpoch
        sizeLock.unlock()
        let colorState = snapshotColorPipelineState()
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            setRenderSkipReason("zeroDrawable")
            return (false, false)
        }

        var uniforms = colorUniforms ?? self.lastColorUniforms
        uniforms.edr_headroom = currentEDRHeadroom

        guard let queue = commandQueue,
              let cache = textureCache else {
            setRenderSkipReason("noQueueOrCache")
            return (false, false)
        }
        guard let drawable = metalLayer.nextDrawable() else {
            setRenderSkipReason("nilNextDrawable")
            return (false, false)
        }

        let cleanWidth = CVPixelBufferGetWidth(pixelBuffer)
        let cleanHeight = CVPixelBufferGetHeight(pixelBuffer)
        let sar = Double(uniforms.ycc_offset.3 > 0.05 ? uniforms.ycc_offset.3 : 1.0)
        let videoWidth = Double(cleanWidth) * sar
        let videoHeight = Double(cleanHeight)
        var scale = calculateScale(
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            drawableWidth: drawable.texture.width,
            drawableHeight: drawable.texture.height
        )

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let result: (rendered: Bool, synthesized: Bool)

        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let pipeline = pipelineVideoMaster else {
                setRenderSkipReason("noPipeline8")
                return (false, false)
            }
            uniforms.bit_depth = 8
            result = renderBiPlanar(pixelBuffer: pixelBuffer,
                                    pipeline: pipeline,
                                    scale: &scale,
                                    uniforms: &uniforms,
                                    colorOverride: colorState.override,
                                    frameSeed: colorState.frameSeed,
                                    drawable: drawable,
                                    queue: queue,
                                    cache: cache,
                                    is10Bit: false,
                                    superFrameMode: activeSuperFrameMode,
                                    requestedMode: sfCtrl.mode,
                                    isNewFrame: isNewFrame,
                                    superFrame: effectiveSF)

        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             0x78343230, // 'x420'
             0x78663230, // 'xf20'
             0x70303130, // 'p010'
             0x73343230: // 's420'
            guard let pipeline = pipelineVideoMaster else {
                setRenderSkipReason("noPipeline10")
                return (false, false)
            }
            if uniforms.bit_depth < 10 { uniforms.bit_depth = 10 }
            result = renderBiPlanar(pixelBuffer: pixelBuffer,
                                    pipeline: pipeline,
                                    scale: &scale,
                                    uniforms: &uniforms,
                                    colorOverride: colorState.override,
                                    frameSeed: colorState.frameSeed,
                                    drawable: drawable,
                                    queue: queue,
                                    cache: cache,
                                    is10Bit: true,
                                    superFrameMode: activeSuperFrameMode,
                                    requestedMode: sfCtrl.mode,
                                    isNewFrame: isNewFrame,
                                    superFrame: effectiveSF)

        case kCVPixelFormatType_32BGRA,
             0x42475241: // 'BGRA'
            guard let pipeline = pipelineBGRA else {
                setRenderSkipReason("noPipelineBGRA")
                return (false, false)
            }
            result = renderBGRA(pixelBuffer: pixelBuffer,
                                pipeline: pipeline,
                                scale: &scale,
                                uniforms: uniforms,
                                colorOverride: colorState.override,
                                frameSeed: colorState.frameSeed,
                                drawable: drawable,
                                queue: queue,
                                cache: cache,
                                superFrameMode: activeSuperFrameMode,
                                requestedMode: sfCtrl.mode,
                                isNewFrame: isNewFrame,
                                superFrame: effectiveSF)

        default:
            let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
            if planeCount == 2 {
                guard let pipeline = pipelineVideoMaster else { return (false, false) }
                result = renderBiPlanar(pixelBuffer: pixelBuffer,
                                        pipeline: pipeline,
                                        scale: &scale,
                                        uniforms: &uniforms,
                                        colorOverride: colorState.override,
                                        frameSeed: colorState.frameSeed,
                                        drawable: drawable,
                                        queue: queue,
                                        cache: cache,
                                        is10Bit: false,
                                        superFrameMode: activeSuperFrameMode,
                                        requestedMode: sfCtrl.mode,
                                        isNewFrame: isNewFrame,
                                        superFrame: effectiveSF)
            } else {
                guard let pipeline = pipelineBGRA else { return (false, false) }
                result = renderBGRA(pixelBuffer: pixelBuffer,
                                    pipeline: pipeline,
                                    scale: &scale,
                                    uniforms: uniforms,
                                    colorOverride: colorState.override,
                                    frameSeed: colorState.frameSeed,
                                    drawable: drawable,
                                    queue: queue,
                                    cache: cache,
                                    superFrameMode: activeSuperFrameMode,
                                    requestedMode: sfCtrl.mode,
                                    isNewFrame: isNewFrame,
                                    superFrame: effectiveSF)
            }
        }

        if result.rendered {
            self.lastPixelBuffer = pixelBuffer
            self.lastColorUniforms = uniforms
            snapshotLock.lock()
            self.snapshotPixelBuffer = pixelBuffer
            self.snapshotColorUniforms = uniforms
            snapshotLock.unlock()
            sizeLock.lock()
            _renderedRedrawGeneration = requestGenAtStart
            if _clearEpoch == entryClearEpoch && _pendingClearFrame {
                _pendingClearFrame = false
                _clearEpoch &+= 1
            }
            sizeLock.unlock()
        }
        return result
    }

    internal func encodeSubtitleOverlayIfNeeded(
        encoder: MTLRenderCommandEncoder,
        scale: SIMD2<Float>,
        edrHeadroom: Float,
        transferFn: Int32
    ) {
        guard hasActiveSubtitle,
              let subPipe = pipelineSubtitle,
              let subTex = subtitleTexture else {
            return
        }
        sizeLock.lock()
        let peakNits = _subtitleHDRPeakNits
        // Subtitle texture already covers the full window viewport (including letterbox bars),
        // so draw at full NDC scale (1, 1) and apply full-viewport liftNDC directly.
        let liftNDC = currentSubtitleLiftNDC
        sizeLock.unlock()
        var subVU = DKVertexUniforms(
            scale: SIMD2<Float>(1.0, 1.0),
            pad: SIMD2<Float>(peakNits, liftNDC),
            uvRect: SIMD4<Float>(0, 0, 1, 1)
        )
        var subFU = DKSubtitleFragmentUniforms(edr_headroom: edrHeadroom, transfer_fn: transferFn)
        encoder.setRenderPipelineState(subPipe)
        encoder.setVertexBytes(&subVU, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(subTex, index: 0)
        encoder.setFragmentBytes(&subFU, length: MemoryLayout<DKSubtitleFragmentUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func renderBiPlanar(pixelBuffer: CVPixelBuffer,
                                pipeline: MTLRenderPipelineState,
                                scale: inout SIMD2<Float>,
                                uniforms: inout DKGpuColorUniforms,
                                colorOverride: DKVideoColorOverride,
                                frameSeed: UInt32,
                                drawable: CAMetalDrawable,
                                queue: MTLCommandQueue,
                                cache: CVMetalTextureCache,
                                is10Bit: Bool,
                                superFrameMode: DKSuperFrameMode,
                                requestedMode: DKSuperFrameMode,
                                isNewFrame: Bool,
                                superFrame: DKSuperFrameRenderRequest) -> (rendered: Bool, synthesized: Bool) {
        let widthY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let heightY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let widthUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let heightUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let cleanW = CVPixelBufferGetWidth(pixelBuffer)
        let cleanH = CVPixelBufferGetHeight(pixelBuffer)

        let yPixelFormat: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvPixelFormat: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        var yTextureRef: CVMetalTexture?
        let statusY = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            yPixelFormat, widthY, heightY, 0, &yTextureRef
        )

        var uvTextureRef: CVMetalTexture?
        let statusUV = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            uvPixelFormat, widthUV, heightUV, 1, &uvTextureRef
        )

        guard statusY == kCVReturnSuccess, statusUV == kCVReturnSuccess,
              let yTex = yTextureRef.flatMap({ CVMetalTextureGetTexture($0) }),
              let uvTex = uvTextureRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
            setRenderSkipReason("cvTex(\(statusY),\(statusUV),pf=\(pixelFormatStr(CVPixelBufferGetPixelFormatType(pixelBuffer))))")
            return (false, false)
        }

        guard let buffer = queue.makeCommandBuffer() else {
            setRenderSkipReason("cmdBufFail")
            return (false, false)
        }

        let uMax = widthY > 0 ? min(1.0, Float(cleanW) / Float(widthY)) : 1.0
        let vMax = heightY > 0 ? min(1.0, Float(cleanH) / Float(heightY)) : 1.0

        let itmDecision = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: colorOverride)
        var sceneStatsBuffer: MTLBuffer? = nil
        var pendingSceneLuminance: DKSceneLuminanceTelemetry = .neutralFallback
        var usedLuminanceAnalyzer: DKSceneLuminanceAnalyzer? = nil
        let needsSDRSceneStats = (colorOverride.dynamicRangeBoost != .off
            || (colorOverride.colorMode == .bright && colorOverride.dynamicRange != .sdr))
        if needsSDRSceneStats && uniforms.transfer_fn == 0 && uniforms.use_dovi_chain == 0 && uniforms.edr_headroom > 1.05,
           let dev = device {
            if sceneLuminanceAnalyzer == nil || sceneLuminanceAnalyzer?.deviceRegistryID != dev.registryID {
                sceneLuminanceAnalyzer = DKSceneLuminanceAnalyzer(device: dev, commandQueue: queue)
            }
            if let analyzer = sceneLuminanceAnalyzer {
                analyzer.isHUDReadbackEnabled = telemetryReadbackEnabled
                let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
                let isFullRange = (pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
                sceneStatsBuffer = analyzer.encode(commandBuffer: buffer, lumaTexture: yTex, isFullRange: isFullRange)
                let readback = analyzer.hudReadback()
                usedLuminanceAnalyzer = analyzer
                let projectedDispatches = analyzer.dispatchCount + 1
                pendingSceneLuminance = readback.map { .live(logAvg: $0.emaKey, peak: $0.emaPeak, dispatchCount: projectedDispatches) } ?? .livePendingReadback(dispatchCount: projectedDispatches)
            }
        }

        let usedSuperFrameEngine: DKSuperFrameEngine?
        if let target = superFrame.lookaheadTarget {
            usedSuperFrameEngine = encodeSuperFrameLookaheadPair(
                commandBuffer: buffer, cache: cache, startPixelBuffer: pixelBuffer, startPts: superFrame.sourcePts,
                startUniforms: uniforms, target: target, width: cleanW, height: cleanH,
                colorOverride: colorOverride, mode: superFrameMode
            )
        } else {
            usedSuperFrameEngine = encodeSuperFrameIngestBiPlanar(
                commandBuffer: buffer, pipeline: pipeline, yTex: yTex, uvTex: uvTex,
                cleanW: cleanW, cleanH: cleanH, uMax: uMax, vMax: vMax,
                uniforms: &uniforms, colorOverride: colorOverride, mode: superFrameMode, sourcePts: superFrame.sourcePts
            )
        }

        // When cadence is locked with a valid pair, synthesize & present at exact monotonic
        // `alpha` on the SAME command buffer so source-frame arrivals never jump forward in time.
        if let sfResult = tryPresentSynthesizedOnSourceBuffer(
            commandBuffer: buffer,
            drawable: drawable,
            cache: cache,
            engine: usedSuperFrameEngine,
            synthesisAlpha: superFrame.synthesisAlpha,
            cutSnapAlpha: superFrame.cutSnapAlpha,
            superFrameMode: superFrameMode,
            scale: scale,
            uniforms: &uniforms,
            colorOverride: colorOverride,
            frameSeed: frameSeed,
            itmDecision: itmDecision,
            usedLuminanceAnalyzer: usedLuminanceAnalyzer,
            sceneStatsBuffer: sceneStatsBuffer,
            pendingSceneLuminance: pendingSceneLuminance,
            pathPrefix: "biplanar"
        ) {
            return sfResult
        }
        if let srResult = tryPresentWithSuperResolutionBiPlanar(commandBuffer: buffer, drawable: drawable, cache: cache, pipeline: pipeline, yTex: yTex, uvTex: uvTex, cleanW: cleanW, cleanH: cleanH, uMax: uMax, vMax: vMax, scale: scale, uniforms: &uniforms, colorOverride: colorOverride, frameSeed: frameSeed, itmDecision: itmDecision, usedLuminanceAnalyzer: usedLuminanceAnalyzer, sceneStatsBuffer: sceneStatsBuffer, pendingSceneLuminance: pendingSceneLuminance, usedSuperFrameEngine: usedSuperFrameEngine, requestedMode: requestedMode, isNewFrame: isNewFrame, cadenceBypassReason: superFrame.cadenceBypassReason) {
            return srResult
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            setRenderSkipReason("cmdBufFail")
            usedLuminanceAnalyzer?.discardPendingDispatch()
            usedSuperFrameEngine?.discardPendingTelemetry()
            return (false, false)
        }

        recordITMTelemetry(active: itmDecision.active, bypassReason: itmDecision.bypassReason)
        if let analyzer = usedLuminanceAnalyzer {
            analyzer.commitPendingDispatch()
            recordSceneLuminanceTelemetry(pendingSceneLuminance)
        } else {
            recordSceneLuminanceTelemetry(.neutralFallback)
        }
        if let engine = usedSuperFrameEngine {
            engine.commitPendingTelemetry()
            recordSuperFrameCounters(flowDispatchCount: engine.flowDispatchCount, synthFrameCount: engine.synthFrameCount, sourceFrameCount: engine.sourceFrameCount, sceneCutCount: engine.sceneCutCount, hasValidPair: engine.hasValidPair)
        }
        recordSuperFrameBypassReason(DKSuperFrameBypassDecision.evaluate(mode: requestedMode, pixelFormat: metalLayer.pixelFormat, isNewFrame: isNewFrame, device: device, engine: superFrameEngine, cadenceBypassReason: superFrame.cadenceBypassReason))
        rifeState.recordDirectFrameTelemetry(requestedMode: requestedMode, device: device)
        recordHistoryTextureBytes(superFrameEngine?.allocatedHistoryBytes ?? 0)
        recordRenderPath("biplanar")

        let viewportSize = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        var vu = DKVertexUniforms(scale: scale, uvRect: SIMD4<Float>(0.0, 0.0, uMax, vMax))
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: colorOverride,
            viewportSize: viewportSize,
            frameSeed: frameSeed
        )
        var neutralStats = DKSceneLuminanceStats()

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        if let statsBuf = sceneStatsBuffer {
            encoder.setFragmentBuffer(statsBuf, offset: 0, index: 2)
        } else {
            encoder.setFragmentBytes(&neutralStats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encodeSubtitleOverlayIfNeeded(encoder: encoder, scale: scale, edrHeadroom: uniforms.edr_headroom, transferFn: uniforms.transfer_fn)
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return (true, false)
    }

    private func renderBGRA(pixelBuffer: CVPixelBuffer,
                            pipeline: MTLRenderPipelineState,
                            scale: inout SIMD2<Float>,
                            uniforms: DKGpuColorUniforms,
                            colorOverride: DKVideoColorOverride,
                            frameSeed: UInt32,
                            drawable: CAMetalDrawable,
                            queue: MTLCommandQueue,
                            cache: CVMetalTextureCache,
                            superFrameMode: DKSuperFrameMode,
                            requestedMode: DKSuperFrameMode,
                            isNewFrame: Bool,
                            superFrame: DKSuperFrameRenderRequest) -> (rendered: Bool, synthesized: Bool) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        var bgraTextureRef: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            .bgra8Unorm, width, height, 0, &bgraTextureRef
        )

        guard status == kCVReturnSuccess,
              let bgraTex = bgraTextureRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
            return (false, false)
        }

        guard let buffer = queue.makeCommandBuffer() else {
            return (false, false)
        }

        let usedSuperFrameEngine: DKSuperFrameEngine?
        if let target = superFrame.lookaheadTarget {
            usedSuperFrameEngine = encodeSuperFrameLookaheadPair(
                commandBuffer: buffer, cache: cache, startPixelBuffer: pixelBuffer, startPts: superFrame.sourcePts,
                startUniforms: uniforms, target: target, width: width, height: height,
                colorOverride: colorOverride, mode: superFrameMode
            )
        } else {
            usedSuperFrameEngine = encodeSuperFrameIngestBGRA(
                commandBuffer: buffer, bgraPipeline: pipeline, bgraTex: bgraTex,
                width: width, height: height, uniforms: uniforms,
                colorOverride: colorOverride, mode: superFrameMode, sourcePts: superFrame.sourcePts
            )
        }

        let itmDecision = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: colorOverride)
        var mutableUniforms = uniforms
        if let sfResult = tryPresentSynthesizedOnSourceBuffer(
            commandBuffer: buffer,
            drawable: drawable,
            cache: cache,
            engine: usedSuperFrameEngine,
            synthesisAlpha: superFrame.synthesisAlpha,
            cutSnapAlpha: superFrame.cutSnapAlpha,
            superFrameMode: superFrameMode,
            scale: scale,
            uniforms: &mutableUniforms,
            colorOverride: colorOverride,
            frameSeed: frameSeed,
            itmDecision: itmDecision,
            usedLuminanceAnalyzer: nil,
            sceneStatsBuffer: nil,
            pendingSceneLuminance: .neutralFallback,
            pathPrefix: "bgra"
        ) {
            return sfResult
        }
        if let srResult = tryPresentWithSuperResolutionBGRA(commandBuffer: buffer, drawable: drawable, cache: cache, bgraPipeline: pipeline, bgraTex: bgraTex, width: width, height: height, scale: scale, uniforms: &mutableUniforms, colorOverride: colorOverride, frameSeed: frameSeed, itmDecision: itmDecision, usedSuperFrameEngine: usedSuperFrameEngine, requestedMode: requestedMode, isNewFrame: isNewFrame, cadenceBypassReason: superFrame.cadenceBypassReason) {
            return srResult
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            usedSuperFrameEngine?.discardPendingTelemetry()
            return (false, false)
        }

        let viewportSize = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        var vu = DKVertexUniforms(scale: scale, uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: colorOverride,
            viewportSize: viewportSize,
            frameSeed: frameSeed
        )
        recordITMTelemetry(active: itmDecision.active, bypassReason: itmDecision.bypassReason)
        recordSceneLuminanceTelemetry(.neutralFallback)
        if let engine = usedSuperFrameEngine {
            engine.commitPendingTelemetry()
            recordSuperFrameCounters(flowDispatchCount: engine.flowDispatchCount, synthFrameCount: engine.synthFrameCount, sourceFrameCount: engine.sourceFrameCount, sceneCutCount: engine.sceneCutCount, hasValidPair: engine.hasValidPair)
        }
        recordSuperFrameBypassReason(DKSuperFrameBypassDecision.evaluate(mode: requestedMode, pixelFormat: metalLayer.pixelFormat, isNewFrame: isNewFrame, device: device, engine: superFrameEngine, cadenceBypassReason: superFrame.cadenceBypassReason))
        rifeState.recordDirectFrameTelemetry(requestedMode: requestedMode, device: device)
        recordHistoryTextureBytes(superFrameEngine?.allocatedHistoryBytes ?? 0)
        recordRenderPath("bgra")
        var neutralStats = DKSceneLuminanceStats()
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(bgraTex, index: 0)
        encoder.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        encoder.setFragmentBytes(&neutralStats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encodeSubtitleOverlayIfNeeded(encoder: encoder, scale: scale, edrHeadroom: uniforms.edr_headroom, transferFn: 0)
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return (true, false)
    }
}
