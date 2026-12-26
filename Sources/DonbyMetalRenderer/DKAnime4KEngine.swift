import Foundation
import Metal

/// Execution plan decided before allocating or encoding Anime4K GPU work.
internal enum DKAnime4KExecutionPlan: Equatable {
    case upscale2x(outputWidth: Int, outputHeight: Int)
    case restore1x(outputWidth: Int, outputHeight: Int)
    case bypass(DKSuperResolutionBypassReason)
}

/// Cached compiled Metal compute pipelines + unified weight buffer for Anime4K per GPU device.
private final class DKAnime4KDeviceCache {
    let pipelinePrepare: MTLComputePipelineState
    let pipelineStatsMaxH: MTLComputePipelineState
    let pipelineStatsMaxV: MTLComputePipelineState
    let pipelineConvIn: MTLComputePipelineState
    let pipelineConvHidden: MTLComputePipelineState
    let pipelineRestoreDense: MTLComputePipelineState
    let pipelineUpscaleDenseFinalize: MTLComputePipelineState
    let weightBuffer: MTLBuffer

    private static let cacheLock = NSLock()
    private static var cache: [UInt64: DKAnime4KDeviceCache] = [:]

    private init?(device: MTLDevice) {
        let opts = MTLCompileOptions()
        opts.fastMathEnabled = true
        guard let library = try? device.makeLibrary(source: DKAnime4KShaders.source, options: opts) else { return nil }
        func pipe(_ name: String) -> MTLComputePipelineState? {
            guard let fn = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: fn)
        }
        guard let pPrepare = pipe("a4k_prepare_srgb_and_hdr"),
              let pStatsH = pipe("a4k_statsmax_h"),
              let pStatsV = pipe("a4k_statsmax_v"),
              let pConvIn = pipe("a4k_conv3x3_in"),
              let pConvHidden = pipe("a4k_conv3x3_hidden"),
              let pRestoreDense = pipe("a4k_restore_dense"),
              let pUpscaleFinalize = pipe("a4k_upscale_dense_finalize"),
              pConvIn.maxTotalThreadsPerThreadgroup >= 256,
              pConvHidden.maxTotalThreadsPerThreadgroup >= 256,
              let weights = DKAnime4KWeights.makeWeightBuffer(device: device) else {
            return nil
        }
        pipelinePrepare = pPrepare
        pipelineStatsMaxH = pStatsH
        pipelineStatsMaxV = pStatsV
        pipelineConvIn = pConvIn
        pipelineConvHidden = pConvHidden
        pipelineRestoreDense = pRestoreDense
        pipelineUpscaleDenseFinalize = pUpscaleFinalize
        weightBuffer = weights
    }

    static func shared(for device: MTLDevice) -> DKAnime4KDeviceCache? {
        let key = device.registryID
        cacheLock.lock()
        if let existing = cache[key] { cacheLock.unlock(); return existing }
        cacheLock.unlock()

        guard let created = DKAnime4KDeviceCache(device: device) else { return nil }
        cacheLock.lock()
        let result: DKAnime4KDeviceCache
        if let raced = cache[key] {
            result = raced
        } else {
            cache[key] = created
            result = created
        }
        cacheLock.unlock()
        return result
    }
}

/// Real-time Anime4K v4.0.1 Metal compute engine supporting Mode A, Mode B, and Mode C over
/// linear Display P3 `.rgba16Float` frames with lossless HDR > 1.0 highlight preservation.
/// Not thread-safe by itself -- callers serialize GPU encoding via `DKMetalLayerView.renderLock`.
internal final class DKAnime4KEngine {
    let deviceRegistryID: UInt64

    private let device: MTLDevice
    private let pipelines: DKAnime4KDeviceCache
    private let timingLock = NSLock()
    private var _lastGpuMs: Double = 0

    // Lazily allocated private intermediate textures (reused across frames; 7 feature textures total).
    private var texWidth: Int = 0
    private var texHeight: Int = 0
    private var srgbTex: MTLTexture?
    private var hdrExcessTex: MTLTexture?
    private var statsTmpTex: MTLTexture?
    private var statsMaxTex: MTLTexture?
    private var featTex: [MTLTexture] = []
    private var restoredTex: MTLTexture?
    private var output2xTex: MTLTexture?

    private(set) var allocatedTextureBytes: Int = 0

    var lastGpuMs: Double {
        timingLock.lock()
        defer { timingLock.unlock() }
        return _lastGpuMs
    }

    init?(device: MTLDevice) {
        guard DKSuperResolutionCapability.isAnime4KSupported(device: device),
              let shared = DKAnime4KDeviceCache.shared(for: device) else {
            return nil
        }
        self.device = device
        self.deviceRegistryID = device.registryID
        self.pipelines = shared
    }

    /// Evaluates whether Anime4K should run 2x upscale, 1x restore-only, or auto-bypass.
    static func executionPlan(
        sourceWidth: Int,
        sourceHeight: Int,
        targetVideoWidth: Int,
        targetVideoHeight: Int,
        preset: DKAnime4KPreset
    ) -> DKAnime4KExecutionPlan {
        guard sourceWidth >= 16, sourceHeight >= 16 else { return .bypass(.allocationFailed) }
        let wants2x = (targetVideoWidth > Int(Double(sourceWidth) * 1.05) || targetVideoHeight > Int(Double(sourceHeight) * 1.05))
            && (sourceWidth * 2 <= 4096 && sourceHeight * 2 <= 4096)
        if wants2x {
            return .upscale2x(outputWidth: sourceWidth * 2, outputHeight: sourceHeight * 2)
        }
        if sourceWidth > 2048 || sourceHeight > 2048 || preset == .modeC {
            return .bypass(.sourceAlreadyAtTarget)
        }
        return .restore1x(outputWidth: sourceWidth, outputHeight: sourceHeight)
    }

    /// Encodes Anime4K v4.0.1 restoration and/or 2x upscaling onto `commandBuffer`.
    func encode(
        commandBuffer: MTLCommandBuffer,
        inputTexture: MTLTexture,
        targetVideoWidth: Int,
        targetVideoHeight: Int,
        preset: DKAnime4KPreset,
        onGpuTimeMs: ((Double) -> Void)? = nil
    ) -> DKSuperResolutionEncodeOutcome {
        guard inputTexture.pixelFormat == .rgba16Float else { return .bypassed(.pixelFormatNotEDR) }
        let w = inputTexture.width
        let h = inputTexture.height
        let plan = Self.executionPlan(
            sourceWidth: w, sourceHeight: h,
            targetVideoWidth: targetVideoWidth, targetVideoHeight: targetVideoHeight,
            preset: preset
        )
        let needs2x: Bool
        let needsRestored: Bool
        switch plan {
        case .bypass(let reason): return .bypassed(reason)
        case .restore1x: needs2x = false; needsRestored = true
        case .upscale2x: needs2x = true; needsRestored = (preset != .modeC)
        }

        guard ensureTargets(width: w, height: h, needsRestored: needsRestored, needs2x: needs2x),
              let srgb = srgbTex, let hdrExcess = hdrExcessTex,
              let statsTmp = statsTmpTex, let statsMax = statsMaxTex,
              featTex.count == 7,
              let enc = commandBuffer.makeComputeCommandEncoder() else {
            return .bypassed(.allocationFailed)
        }
        enc.label = "donby_anime4k_\(preset.displayLabel)"

        // Step 1 & 2: Linear->sRGB + HDR excess split, followed by Clamp_Highlights 5x5 max luma.
        var baseU = DKAnime4KPassUniforms(width: UInt32(w), height: UInt32(h), weightOffsetVec4: 0, flags: 0)
        dispatch2D(enc, pipelines.pipelinePrepare, width: w, height: h) {
            enc.setTexture(inputTexture, index: 0); enc.setTexture(srgb, index: 1); enc.setTexture(hdrExcess, index: 2)
            enc.setBytes(&baseU, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 0)
        }
        dispatch2D(enc, pipelines.pipelineStatsMaxH, width: w, height: h) {
            enc.setTexture(srgb, index: 0); enc.setTexture(statsTmp, index: 1)
            enc.setBytes(&baseU, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 0)
        }
        dispatch2D(enc, pipelines.pipelineStatsMaxV, width: w, height: h) {
            enc.setTexture(statsTmp, index: 0); enc.setTexture(statsMax, index: 1)
            enc.setBytes(&baseU, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 0)
        }

        // Step 3: Execute CNN preset (Mode A / Mode B / Mode C).
        let finalOutput: MTLTexture
        switch plan {
        case .restore1x:
            guard let restored = restoredTex else { enc.endEncoding(); return .bypassed(.allocationFailed) }
            let model: DKAnime4KModel = (preset == .modeB) ? .restoreSoftM : .restoreM
            encodeCNNBody(encoder: enc, inputSrgb: srgb, model: model, width: w, height: h)
            encodeDenseFinal(
                encoder: enc, pipeline: pipelines.pipelineRestoreDense,
                baseSrgb: srgb, statsMax: statsMax, hdrExcess: hdrExcess, outTex: restored,
                model: model, width: w, height: h, flags: 1
            )
            finalOutput = restored

        case .upscale2x:
            guard let out2x = output2xTex else { enc.endEncoding(); return .bypassed(.allocationFailed) }
            if preset == .modeA || preset == .modeB {
                guard let restored = restoredTex else { enc.endEncoding(); return .bypassed(.allocationFailed) }
                let restoreModel: DKAnime4KModel = (preset == .modeB) ? .restoreSoftM : .restoreM
                encodeCNNBody(encoder: enc, inputSrgb: srgb, model: restoreModel, width: w, height: h)
                encodeDenseFinal(
                    encoder: enc, pipeline: pipelines.pipelineRestoreDense,
                    baseSrgb: srgb, statsMax: statsMax, hdrExcess: hdrExcess, outTex: restored,
                    model: restoreModel, width: w, height: h, flags: 0
                )
                encodeCNNBody(encoder: enc, inputSrgb: restored, model: .upscaleX2M, width: w, height: h)
                encodeDenseFinal(
                    encoder: enc, pipeline: pipelines.pipelineUpscaleDenseFinalize,
                    baseSrgb: restored, statsMax: statsMax, hdrExcess: hdrExcess, outTex: out2x,
                    model: .upscaleX2M, width: w, height: h, flags: 0
                )
            } else {
                encodeCNNBody(encoder: enc, inputSrgb: srgb, model: .upscaleDenoiseX2M, width: w, height: h)
                encodeDenseFinal(
                    encoder: enc, pipeline: pipelines.pipelineUpscaleDenseFinalize,
                    baseSrgb: srgb, statsMax: statsMax, hdrExcess: hdrExcess, outTex: out2x,
                    model: .upscaleDenoiseX2M, width: w, height: h, flags: 0
                )
            }
            finalOutput = out2x

        case .bypass(let reason):
            enc.endEncoding()
            return .bypassed(reason)
        }
        enc.endEncoding()

        commandBuffer.addCompletedHandler { [weak self] cb in
            guard cb.gpuStartTime > 0, cb.gpuEndTime > cb.gpuStartTime else { return }
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
            if let self {
                self.timingLock.lock()
                self._lastGpuMs = ms
                self.timingLock.unlock()
            }
            onGpuTimeMs?(ms)
        }
        return .upscaled(texture: finalOutput, outputWidth: finalOutput.width, outputHeight: finalOutput.height)
    }

    /// Releases all private intermediate and output textures (`allocatedTextureBytes == 0`).
    func teardown() {
        texWidth = 0; texHeight = 0
        srgbTex = nil; hdrExcessTex = nil; statsTmpTex = nil; statsMaxTex = nil
        featTex = []; restoredTex = nil; output2xTex = nil
        allocatedTextureBytes = 0
        timingLock.lock()
        _lastGpuMs = 0
        timingLock.unlock()
    }

    // MARK: - Private Encode & Resource Helpers

    private func encodeCNNBody(
        encoder: MTLComputeCommandEncoder,
        inputSrgb: MTLTexture,
        model: DKAnime4KModel,
        width: Int,
        height: Int
    ) {
        let modelBase = model.baseVec4Offset
        var u0 = DKAnime4KPassUniforms(width: UInt32(width), height: UInt32(height), weightOffsetVec4: UInt32(modelBase + DKAnime4KWeights.layer0Vec4Offset), flags: 0)
        dispatchFixed16x16(encoder, pipelines.pipelineConvIn, width: width, height: height) {
            encoder.setTexture(inputSrgb, index: 0)
            encoder.setTexture(featTex[0], index: 1)
            encoder.setBuffer(pipelines.weightBuffer, offset: 0, index: 0)
            encoder.setBytes(&u0, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 1)
        }
        for layer in 1...6 {
            let off = modelBase + DKAnime4KWeights.hiddenLayerBaseVec4Offset + (layer - 1) * DKAnime4KWeights.hiddenLayerStrideVec4
            var ul = DKAnime4KPassUniforms(width: UInt32(width), height: UInt32(height), weightOffsetVec4: UInt32(off), flags: 0)
            dispatchFixed16x16(encoder, pipelines.pipelineConvHidden, width: width, height: height) {
                encoder.setTexture(featTex[layer - 1], index: 0)
                encoder.setTexture(featTex[layer], index: 1)
                encoder.setBuffer(pipelines.weightBuffer, offset: 0, index: 0)
                encoder.setBytes(&ul, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 1)
            }
        }
    }

    private func encodeDenseFinal(
        encoder: MTLComputeCommandEncoder,
        pipeline: MTLComputePipelineState,
        baseSrgb: MTLTexture,
        statsMax: MTLTexture,
        hdrExcess: MTLTexture,
        outTex: MTLTexture,
        model: DKAnime4KModel,
        width: Int,
        height: Int,
        flags: UInt32
    ) {
        var u = DKAnime4KPassUniforms(
            width: UInt32(width), height: UInt32(height),
            weightOffsetVec4: UInt32(model.baseVec4Offset + DKAnime4KWeights.finalLayerVec4Offset),
            flags: flags
        )
        dispatch2D(encoder, pipeline, width: width, height: height) {
            for i in 0..<7 { encoder.setTexture(featTex[i], index: i) }
            encoder.setTexture(baseSrgb, index: 7)
            encoder.setTexture(statsMax, index: 8)
            encoder.setTexture(hdrExcess, index: 9)
            encoder.setTexture(outTex, index: 10)
            encoder.setBuffer(pipelines.weightBuffer, offset: 0, index: 0)
            encoder.setBytes(&u, length: MemoryLayout<DKAnime4KPassUniforms>.stride, index: 1)
        }
    }

    private func dispatchFixed16x16(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int, bind: () -> Void) {
        encoder.setComputePipelineState(pipeline)
        bind()
        encoder.dispatchThreadgroups(MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    private func dispatch2D(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int, bind: () -> Void) {
        encoder.setComputePipelineState(pipeline)
        bind()
        let tgW = min(16, max(1, pipeline.threadExecutionWidth))
        let tgH = max(1, min(16, min(256, pipeline.maxTotalThreadsPerThreadgroup) / tgW))
        encoder.dispatchThreadgroups(MTLSize(width: (width + tgW - 1) / tgW, height: (height + tgH - 1) / tgH, depth: 1), threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
    }

    private func ensureTargets(width: Int, height: Int, needsRestored: Bool, needs2x: Bool) -> Bool {
        if texWidth != width || texHeight != height || srgbTex == nil || featTex.count != 7 {
            teardown()
            guard let newSrgb = makePrivateTexture(format: .rgba16Float, width: width, height: height),
                  let newHdr = makePrivateTexture(format: .rgba16Float, width: width, height: height),
                  let newStatsTmp = makePrivateTexture(format: .r16Float, width: width, height: height),
                  let newStatsMax = makePrivateTexture(format: .r16Float, width: width, height: height) else {
                return false
            }
            var newFeats: [MTLTexture] = []
            newFeats.reserveCapacity(7)
            for _ in 0..<7 {
                guard let ft = makePrivateTexture(format: .rgba16Float, width: width, height: height) else { return false }
                newFeats.append(ft)
            }
            texWidth = width; texHeight = height
            srgbTex = newSrgb; hdrExcessTex = newHdr; statsTmpTex = newStatsTmp; statsMaxTex = newStatsMax
            featTex = newFeats
        }
        if needsRestored {
            if restoredTex?.width != width || restoredTex?.height != height {
                restoredTex = makePrivateTexture(format: .rgba16Float, width: width, height: height)
                if restoredTex == nil { recomputeAllocatedTextureBytes(); return false }
            }
        } else {
            restoredTex = nil
        }
        if needs2x {
            let outW = width * 2, outH = height * 2
            if output2xTex?.width != outW || output2xTex?.height != outH {
                output2xTex = makePrivateTexture(format: .rgba16Float, width: outW, height: outH)
                if output2xTex == nil { recomputeAllocatedTextureBytes(); return false }
            }
        } else {
            output2xTex = nil
        }
        recomputeAllocatedTextureBytes()
        return true
    }

    private func makePrivateTexture(format: MTLPixelFormat, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite]
        return device.makeTexture(descriptor: desc)
    }

    private func recomputeAllocatedTextureBytes() {
        var total = 0
        func add(_ tex: MTLTexture?, bpp: Int) { if let t = tex { total += t.width * t.height * bpp } }
        add(srgbTex, bpp: 8); add(hdrExcessTex, bpp: 8); add(statsTmpTex, bpp: 2); add(statsMaxTex, bpp: 2)
        for ft in featTex { add(ft, bpp: 8) }
        add(restoredTex, bpp: 8); add(output2xTex, bpp: 8)
        allocatedTextureBytes = total
    }
}
