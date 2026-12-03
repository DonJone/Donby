import AppKit
import MetalKit
import CoreVideo
import CoreGraphics
import DonbyKernelC

// MARK: - Onscreen Rendering, Subtitle Texture Ring & Offscreen Snapshot Context

extension DKMetalLayerView {
    private func consumePendingSubtitleClearLocked() {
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

        metalWorkQueue.async { [weak self] in
            guard let self else { return }
            self.renderLock.lock()
            self.lastPixelBuffer = nil
            self.hasActiveSubtitle = false
            self.subtitleTexture = nil
            self.subtitleTextures = [nil, nil, nil]
            self.subtitleTexWidth = 0
            self.subtitleTexHeight = 0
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
        _ = renderLocked(pixbuf, colorUniforms: lastColorUniforms)
    }

    private func calculateScale(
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

    private func setRenderSkipReason(_ reason: String) {
        sizeLock.lock()
        _lastRenderSkipReason = reason
        sizeLock.unlock()
    }

    private func pixelFormatStr(_ pf: OSType) -> String {
        String(format: "0x%08x", pf)
    }

    @discardableResult
    public func renderPixelBuffer(_ pixelBuffer: CVPixelBuffer, colorUniforms: DKGpuColorUniforms? = nil) -> Bool {
        guard renderLock.try() else {
            setRenderSkipReason("tryLockBusy")
            return false
        }
        defer { renderLock.unlock() }
        return renderLocked(pixelBuffer, colorUniforms: colorUniforms)
    }

    nonisolated static func isTenBitBiPlanar(_ pf: OSType) -> Bool {
        pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
        pf == 0x78343230 || // 'x420'
        pf == 0x78663230 || // 'xf20'
        pf == 0x70303130 || // 'p010'
        pf == 0x73343230    // 's420'
    }

    private func renderLocked(_ pixelBuffer: CVPixelBuffer, colorUniforms: DKGpuColorUniforms?) -> Bool {
        applyPendingMetalConfigLocked()
        consumePendingSubtitleClearLocked()

        sizeLock.lock()
        let drawableSize = cachedDrawableSize
        let requestGenAtStart = _redrawRequestGeneration
        let entryClearEpoch = _clearEpoch
        sizeLock.unlock()
        let colorState = snapshotColorPipelineState()
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            setRenderSkipReason("zeroDrawable")
            return false
        }

        var uniforms = colorUniforms ?? self.lastColorUniforms
        uniforms.edr_headroom = currentEDRHeadroom

        guard let queue = commandQueue,
              let cache = textureCache else {
            setRenderSkipReason("noQueueOrCache")
            return false
        }
        guard let drawable = metalLayer.nextDrawable() else {
            setRenderSkipReason("nilNextDrawable")
            return false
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
        let rendered: Bool

        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let pipeline = pipelineVideoMaster else {
                setRenderSkipReason("noPipeline8")
                return false
            }
            uniforms.bit_depth = 8
            rendered = renderBiPlanar(pixelBuffer: pixelBuffer,
                                      pipeline: pipeline,
                                      scale: &scale,
                                      uniforms: &uniforms,
                                      colorOverride: colorState.override,
                                      frameSeed: colorState.frameSeed,
                                      drawable: drawable,
                                      queue: queue,
                                      cache: cache,
                                      is10Bit: false)

        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             0x78343230, // 'x420'
             0x78663230, // 'xf20'
             0x70303130, // 'p010'
             0x73343230: // 's420'
            guard let pipeline = pipelineVideoMaster else {
                setRenderSkipReason("noPipeline10")
                return false
            }
            if uniforms.bit_depth < 10 { uniforms.bit_depth = 10 }
            rendered = renderBiPlanar(pixelBuffer: pixelBuffer,
                                      pipeline: pipeline,
                                      scale: &scale,
                                      uniforms: &uniforms,
                                      colorOverride: colorState.override,
                                      frameSeed: colorState.frameSeed,
                                      drawable: drawable,
                                      queue: queue,
                                      cache: cache,
                                      is10Bit: true)

        case kCVPixelFormatType_32BGRA,
             0x42475241: // 'BGRA'
            guard let pipeline = pipelineBGRA else {
                setRenderSkipReason("noPipelineBGRA")
                return false
            }
            rendered = renderBGRA(pixelBuffer: pixelBuffer,
                                  pipeline: pipeline,
                                  scale: &scale,
                                  uniforms: uniforms,
                                  colorOverride: colorState.override,
                                  frameSeed: colorState.frameSeed,
                                  drawable: drawable,
                                  queue: queue,
                                  cache: cache)

        default:
            let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
            if planeCount == 2 {
                guard let pipeline = pipelineVideoMaster else { return false }
                rendered = renderBiPlanar(pixelBuffer: pixelBuffer,
                                          pipeline: pipeline,
                                          scale: &scale,
                                          uniforms: &uniforms,
                                          colorOverride: colorState.override,
                                          frameSeed: colorState.frameSeed,
                                          drawable: drawable,
                                          queue: queue,
                                          cache: cache,
                                          is10Bit: false)
            } else {
                guard let pipeline = pipelineBGRA else { return false }
                rendered = renderBGRA(pixelBuffer: pixelBuffer,
                                      pipeline: pipeline,
                                      scale: &scale,
                                      uniforms: uniforms,
                                      colorOverride: colorState.override,
                                      frameSeed: colorState.frameSeed,
                                      drawable: drawable,
                                      queue: queue,
                                      cache: cache)
            }
        }

        if rendered {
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
        return rendered
    }

    /// Computes the full-window subtitle canvas (including letterbox black bars) and exact letterbox margins
    /// so ASS, SRT, and PGS subtitles can render freely into top/bottom black bars at crisp resolution.
    public func subtitleViewportMetrics(videoWidth: Int, videoHeight: Int) -> (canvasW: Int32, canvasH: Int32, marginT: Int32, marginB: Int32, marginL: Int32, marginR: Int32) {
        sizeLock.lock()
        let drawSize = cachedDrawableSize
        sizeLock.unlock()

        let vidW = max(1, videoWidth)
        let vidH = max(1, videoHeight)
        let viewW = drawSize.width > 16 ? drawSize.width : CGFloat(vidW)
        let viewH = drawSize.height > 16 ? drawSize.height : CGFloat(vidH)
        let viewAspect = max(0.25, min(6.0, viewW / max(1.0, viewH)))
        let videoAspect = max(0.25, min(6.0, CGFloat(vidW) / CGFloat(vidH)))

        // Normalize full-window subtitle canvas to <=1920px long edge for crisp typography & fast libass rasterization
        let maxEdge: CGFloat = 1920.0
        let canvasWFloat: CGFloat
        let canvasHFloat: CGFloat
        if viewAspect >= 1.0 {
            canvasWFloat = min(maxEdge, max(960.0, viewW))
            canvasHFloat = max(360.0, (canvasWFloat / viewAspect).rounded())
        } else {
            canvasHFloat = min(maxEdge, max(640.0, viewH))
            canvasWFloat = max(360.0, (canvasHFloat * viewAspect).rounded())
        }
        let canvasW = Int32(max(360, Int(canvasWFloat.rounded())))
        let canvasH = Int32(max(360, Int(canvasHFloat.rounded())))

        let dispW: Int32
        let dispH: Int32
        if videoAspect > viewAspect {
            // Letterboxed (black bars on top & bottom, e.g. 2.39:1 movie on 16:10 display)
            dispW = canvasW
            dispH = Int32(max(1, min(Int(canvasH), Int((CGFloat(canvasW) / videoAspect).rounded()))))
        } else {
            // Pillarboxed (black bars on left & right)
            dispH = canvasH
            dispW = Int32(max(1, min(Int(canvasW), Int((CGFloat(canvasH) * videoAspect).rounded()))))
        }
        let marginT = max(0, (canvasH - dispH) / 2)
        let marginB = max(0, canvasH - dispH - marginT)
        let marginL = max(0, (canvasW - dispW) / 2)
        let marginR = max(0, canvasW - dispW - marginL)
        return (canvasW, canvasH, marginT, marginB, marginL, marginR)
    }

    private func encodeSubtitleOverlayIfNeeded(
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
                                is10Bit: Bool) -> Bool {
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
            return false
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            setRenderSkipReason("cmdBufFail")
            return false
        }

        let uMax = widthY > 0 ? min(1.0, Float(cleanW) / Float(widthY)) : 1.0
        let vMax = heightY > 0 ? min(1.0, Float(cleanH) / Float(heightY)) : 1.0
        let viewportSize = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        var vu = DKVertexUniforms(scale: scale, uvRect: SIMD4<Float>(0.0, 0.0, uMax, vMax))
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: colorOverride,
            viewportSize: viewportSize,
            frameSeed: frameSeed
        )

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encodeSubtitleOverlayIfNeeded(encoder: encoder, scale: scale, edrHeadroom: uniforms.edr_headroom, transferFn: uniforms.transfer_fn)
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return true
    }

    private func renderBGRA(pixelBuffer: CVPixelBuffer,
                            pipeline: MTLRenderPipelineState,
                            scale: inout SIMD2<Float>,
                            uniforms: DKGpuColorUniforms,
                            colorOverride: DKVideoColorOverride,
                            frameSeed: UInt32,
                            drawable: CAMetalDrawable,
                            queue: MTLCommandQueue,
                            cache: CVMetalTextureCache) -> Bool {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        var bgraTextureRef: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            .bgra8Unorm, width, height, 0, &bgraTextureRef
        )

        guard status == kCVReturnSuccess,
              let bgraTex = bgraTextureRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
            return false
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: passDesc) else {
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
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        encoder.setFragmentTexture(bgraTex, index: 0)
        encoder.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encodeSubtitleOverlayIfNeeded(encoder: encoder, scale: scale, edrHeadroom: uniforms.edr_headroom, transferFn: 0)
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return true
    }
}
