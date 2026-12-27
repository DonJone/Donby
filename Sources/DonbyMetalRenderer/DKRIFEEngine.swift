import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

// MARK: - AI Super Frame Hardware Capability

extension DKSuperFrameCapability {
    private static let aiLock = NSLock()
    private static var aiCache: [UInt64: Bool] = [:]

    /// Returns whether `device` can run Metal MPSGraph AI Super Frame (RIFE).
    /// Requires macOS 13.1+ (for `MPSGraph.sampleGrid`), Apple Silicon GPU (`.apple7`+),
    /// `>= 2 GB` recommended working set, and base Super Frame support.
    public static func isAISupported(device: MTLDevice) -> Bool {
        let key = device.registryID

        aiLock.lock()
        if let cached = aiCache[key] {
            aiLock.unlock()
            return cached
        }
        aiLock.unlock()

        let result: Bool
        if #available(macOS 13.1, *) {
            let baseOK = isSupported(device: device)
            let appleSiliconOK = device.supportsFamily(.apple7)
            let memoryOK = device.recommendedMaxWorkingSetSize >= 2 * 1024 * 1024 * 1024
            result = baseOK && appleSiliconOK && memoryOK
        } else {
            result = false
        }

        aiLock.lock()
        aiCache[key] = result
        aiLock.unlock()

        return result
    }

    public static func isDefaultDeviceAISupported() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return isAISupported(device: dev)
    }
}

// MARK: - RIFE Runtime Engine

/// Asynchronous Metal MPSGraph runtime engine for RIFE v4.25-lite / v4.26 AI Super Frame.
///
/// Compilation runs off the render thread on a dedicated serial `.userInitiated` queue so
/// neither `MainActor` nor `renderLock` ever stalls while compiling graphs. Working buffers
/// and PTS-keyed `Head` feature caches are owned by the render thread (`renderLock`).
internal final class DKRIFEEngine: @unchecked Sendable {

    struct CompilationKey: Equatable {
        let modelURL: URL
        let padWidth: Int
        let padHeight: Int
    }

    enum CompilationStatus: Equatable {
        case idle
        case compiling
        case ready
        case failed(String)
    }

    let deviceRegistryID: UInt64
    private let device: MTLDevice

    private let pipelinePrepare: MTLComputePipelineState
    private let pipelineSceneCut: MTLComputePipelineState
    private let pipelineSynthesize: MTLComputePipelineState

    private let stateLock = NSLock()
    private let compileQueue = DispatchQueue(label: "com.donby.metal.rife.compile", qos: .userInitiated)
    private var compileGeneration: UInt64 = 0
    private var compiledKey: CompilationKey?
    private var compilingKey: CompilationKey?
    private var failedKey: CompilationKey?
    private var failedReason: String?
    private var compiledHandle: Any? // `DKRIFECompiledExecutables` on macOS 13.1+
    private var cachedWeightsURL: URL?
    private var cachedWeights: DKRIFEWeights?
    private var _lastInferenceMs: Double = 0
    private var inFlightCommandBuffer: MTLCommandBuffer?

    // Render-thread working buffers (allocated lazily for current `(padW, padH)`).
    private var bufPadWidth: Int = 0
    private var bufPadHeight: Int = 0
    private var prevInputBuf: MTLBuffer?
    private var currInputBuf: MTLBuffer?
    private var prevFeatBuf: MTLBuffer?
    private var currFeatBuf: MTLBuffer?
    private var flowBuf: MTLBuffer?
    private var maskBuf: MTLBuffer?
    private var sceneCutBuf: MTLBuffer?
    private var timestepBufs: [MTLBuffer] = []
    private var timestepSlot: Int = 0

    // PTS/texture feature cache to avoid redundant `Head` encoder passes across alpha ticks.
    private var cachedPrevPts: Double?
    private var cachedCurrPts: Double?
    private var cachedPrevTexID: ObjectIdentifier?
    private var cachedCurrTexID: ObjectIdentifier?
    private var hasCachedPairFeatures: Bool = false
    private(set) var lastWasSceneCut: Bool = false

    /// Default compute precision: full FP32 delivers exact PyTorch parity, fast compile
    /// (~70ms), and real-time GPU inference on Apple Silicon (512x320 for 60 fps, 448x256 for 120 fps).
    static var defaultPrecision: DKRIFEGraphPrecision { .float32 }

    var lastInferenceMs: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastInferenceMs
    }

    var allocatedBufferBytes: Int {
        var total = 0
        for b in [prevInputBuf, currInputBuf, prevFeatBuf, currFeatBuf, flowBuf, maskBuf, sceneCutBuf] {
            total += b?.length ?? 0
        }
        for b in timestepBufs { total += b.length }
        return total
    }

    init?(device: MTLDevice) {
        self.device = device
        self.deviceRegistryID = device.registryID

        guard let library = try? device.makeLibrary(source: DKRIFEShaders.source, options: nil),
              let fnPrep = library.makeFunction(name: "sf_rife_prepare_input"),
              let fnCut = library.makeFunction(name: "sf_rife_scenecut_detect"),
              let fnSynth = library.makeFunction(name: "sf_rife_synthesize_hdr"),
              let pPrep = try? device.makeComputePipelineState(function: fnPrep),
              let pCut = try? device.makeComputePipelineState(function: fnCut),
              let pSynth = try? device.makeComputePipelineState(function: fnSynth) else {
            return nil
        }
        self.pipelinePrepare = pPrep
        self.pipelineSceneCut = pCut
        self.pipelineSynthesize = pSynth
    }

    /// Computes adaptive aspect-preserving inference resolution `(infW, infH)` and 64-aligned
    /// padded graph resolution `(padW, padH)` for a video frame and Super Frame tier.
    static func inferenceDimensions(videoWidth: Int, videoHeight: Int, mode: DKSuperFrameMode) -> (infW: Int, infH: Int, padW: Int, padH: Int) {
        let vw = max(1, videoWidth)
        let vh = max(1, videoHeight)
        let maxLongEdge = (mode == .fps60) ? 512 : 448
        let longEdge = max(vw, vh)
        let scale = min(1.0, Double(maxLongEdge) / Double(longEdge))
        let infW = max(1, min(vw, Int((Double(vw) * scale).rounded())))
        let infH = max(1, min(vh, Int((Double(vh) * scale).rounded())))
        let padW = max(64, ((infW + 63) / 64) * 64)
        let padH = max(64, ((infH + 63) / 64) * 64)
        return (infW, infH, padW, padH)
    }

    /// Triggers non-blocking background weight loading and MPSGraph compilation if needed.
    func prepareAsync(modelURL: URL, width: Int, height: Int, mode: DKSuperFrameMode) {
        guard #available(macOS 13.1, *) else { return }
        let dims = Self.inferenceDimensions(videoWidth: width, videoHeight: height, mode: mode)
        let key = CompilationKey(modelURL: modelURL, padWidth: dims.padW, padHeight: dims.padH)

        stateLock.lock()
        if compiledKey == key && compiledHandle != nil {
            stateLock.unlock()
            return
        }
        if compilingKey == key {
            stateLock.unlock()
            return
        }
        if failedKey == key {
            stateLock.unlock()
            return
        }
        compilingKey = key
        failedKey = nil
        failedReason = nil
        compileGeneration &+= 1
        let gen = compileGeneration
        let existingWeights = (cachedWeightsURL == modelURL) ? cachedWeights : nil
        let dev = self.device
        stateLock.unlock()

        compileQueue.async { [weak self] in
            guard let self else { return }
            do {
                let weights: DKRIFEWeights
                if let existingWeights {
                    weights = existingWeights
                } else {
                    weights = try DKRIFESafeTensorsLoader.load(from: modelURL)
                }

                self.stateLock.lock()
                let stillCurrentBeforeCompile = (self.compileGeneration == gen)
                if stillCurrentBeforeCompile {
                    self.cachedWeightsURL = modelURL
                    self.cachedWeights = weights
                }
                self.stateLock.unlock()
                guard stillCurrentBeforeCompile else { return }

                let compiled = try DKRIFEGraphBuilder.compile(
                    device: dev,
                    weights: weights,
                    padHeight: key.padHeight,
                    padWidth: key.padWidth,
                    precision: Self.defaultPrecision
                )

                self.stateLock.lock()
                if self.compileGeneration == gen {
                    self.compiledKey = key
                    self.compiledHandle = compiled
                    self.compilingKey = nil
                    self.failedKey = nil
                    self.failedReason = nil
                }
                self.stateLock.unlock()
            } catch {
                self.stateLock.lock()
                if self.compileGeneration == gen {
                    self.compilingKey = nil
                    self.failedKey = key
                    self.failedReason = "\(error)"
                }
                self.stateLock.unlock()
            }
        }
    }

    /// Synchronous compilation helper intended for deterministic GPU unit tests.
    @available(macOS 13.1, *)
    func prepareSync(
        weights: DKRIFEWeights,
        width: Int,
        height: Int,
        mode: DKSuperFrameMode,
        precision: DKRIFEGraphPrecision = .mixedFloat16,
        modelURL: URL = URL(fileURLWithPath: "/memory/synthetic.safetensors")
    ) throws {
        let dims = Self.inferenceDimensions(videoWidth: width, videoHeight: height, mode: mode)
        let key = CompilationKey(modelURL: modelURL, padWidth: dims.padW, padHeight: dims.padH)
        let compiled = try DKRIFEGraphBuilder.compile(
            device: device,
            weights: weights,
            padHeight: key.padHeight,
            padWidth: key.padWidth,
            precision: precision
        )
        stateLock.lock()
        compileGeneration &+= 1
        compiledKey = key
        compiledHandle = compiled
        compilingKey = nil
        failedKey = nil
        failedReason = nil
        cachedWeightsURL = modelURL
        cachedWeights = weights
        stateLock.unlock()
    }

    func status(forModelURL modelURL: URL, width: Int, height: Int, mode: DKSuperFrameMode) -> CompilationStatus {
        let dims = Self.inferenceDimensions(videoWidth: width, videoHeight: height, mode: mode)
        let key = CompilationKey(modelURL: modelURL, padWidth: dims.padW, padHeight: dims.padH)
        stateLock.lock()
        defer { stateLock.unlock() }
        if compiledKey == key && compiledHandle != nil { return .ready }
        if compilingKey == key { return .compiling }
        if failedKey == key { return .failed(failedReason ?? "compileFailed") }
        return .idle
    }

    func latestSceneCutStats() -> DKRIFESceneCutStats? {
        guard let sceneCutBuf else { return nil }
        return sceneCutBuf.contents().load(as: DKRIFESceneCutStats.self)
    }

    /// Encodes HDR-preserving RIFE interpolation onto `mpsCommandBuffer`.
    /// Callers MUST obtain the post-inference command buffer via `mpsCommandBuffer.rootCommandBuffer`
    /// because `MPSGraphExecutable.encode` may call `commitAndContinue()`.
    @available(macOS 13.1, *)
    func encodeSynthesize(
        mpsCommandBuffer: MPSCommandBuffer,
        prevRGBA: MTLTexture,
        currRGBA: MTLTexture,
        outRGBA: MTLTexture,
        prevPts: Double?,
        currPts: Double?,
        alpha: Float,
        mode: DKSuperFrameMode,
        cutSnapAlpha: Float = 0.5
    ) -> Bool {
        let fullW = prevRGBA.width
        let fullH = prevRGBA.height
        let dims = Self.inferenceDimensions(videoWidth: fullW, videoHeight: fullH, mode: mode)

        stateLock.lock()
        let handle = compiledHandle as? DKRIFECompiledExecutables
        stateLock.unlock()

        guard let compiled = handle,
              compiled.padWidth == dims.padW,
              compiled.padHeight == dims.padH,
              ensureBuffers(padWidth: dims.padW, padHeight: dims.padH),
              prevInputBuf != nil, currInputBuf != nil,
              prevFeatBuf != nil, currFeatBuf != nil,
              let flowBuf, let maskBuf, let sceneCutBuf,
              !timestepBufs.isEmpty else {
            return false
        }

        let prevTexID = ObjectIdentifier(prevRGBA)
        let currTexID = ObjectIdentifier(currRGBA)
        let samePrev = hasCachedPairFeatures && matchesFrame(cachedPts: cachedPrevPts, cachedTex: cachedPrevTexID, pts: prevPts, tex: prevTexID)
        let sameCurr = hasCachedPairFeatures && matchesFrame(cachedPts: cachedCurrPts, cachedTex: cachedCurrTexID, pts: currPts, tex: currTexID)
        let canPromoteCurrToPrev = hasCachedPairFeatures && !samePrev && matchesFrame(cachedPts: cachedCurrPts, cachedTex: cachedCurrTexID, pts: prevPts, tex: prevTexID)

        if canPromoteCurrToPrev {
            swap(&self.prevInputBuf, &self.currInputBuf)
            swap(&self.prevFeatBuf, &self.currFeatBuf)
        }

        guard let activePrevIn = self.prevInputBuf,
              let activeCurrIn = self.currInputBuf,
              let activePrevFeat = self.prevFeatBuf,
              let activeCurrFeat = self.currFeatBuf else {
            return false
        }

        let needPrepPrev = !(samePrev || canPromoteCurrToPrev)
        let needPrepCurr = !sameCurr
        let needSceneCut = needPrepPrev || needPrepCurr || !hasCachedPairFeatures

        let firstCB = mpsCommandBuffer.rootCommandBuffer
        var prepU = DKRIFEPrepUniforms(
            fullWidth: UInt32(fullW),
            fullHeight: UInt32(fullH),
            infWidth: UInt32(dims.infW),
            infHeight: UInt32(dims.infH),
            padWidth: UInt32(dims.padW),
            padHeight: UInt32(dims.padH),
            cutThreshold: 0.26,
            lumaJumpThreshold: 0.28
        )

        if needPrepPrev || needPrepCurr || needSceneCut {
            guard let enc = firstCB.makeComputeCommandEncoder() else { return false }
            enc.label = "sf_rife_prep"
            if needPrepPrev {
                dispatch2D(enc, pipelinePrepare, width: dims.padW, height: dims.padH) {
                    enc.setTexture(prevRGBA, index: 0)
                    enc.setBuffer(activePrevIn, offset: 0, index: 0)
                    enc.setBytes(&prepU, length: MemoryLayout<DKRIFEPrepUniforms>.stride, index: 1)
                }
            }
            if needPrepCurr {
                dispatch2D(enc, pipelinePrepare, width: dims.padW, height: dims.padH) {
                    enc.setTexture(currRGBA, index: 0)
                    enc.setBuffer(activeCurrIn, offset: 0, index: 0)
                    enc.setBytes(&prepU, length: MemoryLayout<DKRIFEPrepUniforms>.stride, index: 1)
                }
            }
            if needSceneCut {
                enc.setComputePipelineState(pipelineSceneCut)
                enc.setBuffer(activePrevIn, offset: 0, index: 0)
                enc.setBuffer(activeCurrIn, offset: 0, index: 1)
                enc.setBuffer(sceneCutBuf, offset: 0, index: 2)
                enc.setBytes(&prepU, length: MemoryLayout<DKRIFEPrepUniforms>.stride, index: 3)
                enc.dispatchThreadgroups(
                    MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
                )
            }
            enc.endEncoding()
        }

        let imgShape: [NSNumber] = [1, 3, NSNumber(value: dims.padH), NSNumber(value: dims.padW)]
        let featShape: [NSNumber] = [1, 4, NSNumber(value: dims.padH), NSNumber(value: dims.padW)]
        let flowShape: [NSNumber] = [1, 4, NSNumber(value: dims.padH), NSNumber(value: dims.padW)]
        let maskShape: [NSNumber] = [1, 1, NSNumber(value: dims.padH), NSNumber(value: dims.padW)]

        let prevInTD = MPSGraphTensorData(activePrevIn, shape: imgShape, dataType: .float32)
        let currInTD = MPSGraphTensorData(activeCurrIn, shape: imgShape, dataType: .float32)
        let prevFeatTD = MPSGraphTensorData(activePrevFeat, shape: featShape, dataType: .float32)
        let currFeatTD = MPSGraphTensorData(activeCurrFeat, shape: featShape, dataType: .float32)

        if needPrepPrev {
            _ = compiled.encodeExecutable.encode(
                to: mpsCommandBuffer,
                inputs: [prevInTD],
                results: [prevFeatTD],
                executionDescriptor: nil
            )
        }
        if needPrepCurr {
            _ = compiled.encodeExecutable.encode(
                to: mpsCommandBuffer,
                inputs: [currInTD],
                results: [currFeatTD],
                executionDescriptor: nil
            )
        }

        let tsBuf = timestepBufs[timestepSlot]
        timestepSlot = (timestepSlot + 1) % timestepBufs.count
        var clampedAlpha = min(max(alpha, 0.0), 1.0)
        tsBuf.contents().copyMemory(from: &clampedAlpha, byteCount: MemoryLayout<Float>.stride)
        let tsTD = MPSGraphTensorData(tsBuf, shape: [1, 1, 1, 1], dataType: .float32)

        let flowTD = MPSGraphTensorData(flowBuf, shape: flowShape, dataType: .float32)
        let maskTD = MPSGraphTensorData(maskBuf, shape: maskShape, dataType: .float32)
        let ifnetInputs = compiled.orderedIFNetInputs(
            img0: prevInTD,
            img1: currInTD,
            f0: prevFeatTD,
            f1: currFeatTD,
            timestep: tsTD
        )

        _ = compiled.ifnetExecutable.encode(
            to: mpsCommandBuffer,
            inputs: ifnetInputs,
            results: [flowTD, maskTD],
            executionDescriptor: nil
        )

        // Read previous pair's completed scene-cut status for telemetry without stalling GPU.
        if hasCachedPairFeatures {
            lastWasSceneCut = (sceneCutBuf.contents().load(as: DKRIFESceneCutStats.self).isCut != 0)
        } else {
            lastWasSceneCut = false
        }

        let finalCB = mpsCommandBuffer.rootCommandBuffer
        guard let synthEnc = finalCB.makeComputeCommandEncoder() else { return false }
        synthEnc.label = "sf_rife_synth_hdr"
        var synthU = DKRIFESynthUniforms(
            fullWidth: UInt32(fullW),
            fullHeight: UInt32(fullH),
            infWidth: UInt32(dims.infW),
            infHeight: UInt32(dims.infH),
            padWidth: UInt32(dims.padW),
            padHeight: UInt32(dims.padH),
            alpha: clampedAlpha,
            cutSnapAlpha: cutSnapAlpha
        )
        dispatch2D(synthEnc, pipelineSynthesize, width: fullW, height: fullH) {
            synthEnc.setTexture(prevRGBA, index: 0)
            synthEnc.setTexture(currRGBA, index: 1)
            synthEnc.setTexture(outRGBA, index: 2)
            synthEnc.setBuffer(flowBuf, offset: 0, index: 0)
            synthEnc.setBuffer(maskBuf, offset: 0, index: 1)
            synthEnc.setBuffer(sceneCutBuf, offset: 0, index: 2)
            synthEnc.setBytes(&synthU, length: MemoryLayout<DKRIFESynthUniforms>.stride, index: 3)
        }
        synthEnc.endEncoding()

        let submitHostTime = ProcessInfo.processInfo.systemUptime
        let retainedCompiled = compiled
        let retainedBuffers: [MTLBuffer] = [
            activePrevIn, activeCurrIn, activePrevFeat, activeCurrFeat,
            flowBuf, maskBuf, sceneCutBuf, tsBuf
        ]
        stateLock.lock()
        inFlightCommandBuffer = finalCB
        stateLock.unlock()
        finalCB.addCompletedHandler { [weak self] completedCB in
            _ = (retainedCompiled, retainedBuffers)
            guard let self else { return }
            let gpuMs: Double
            let startGPU = firstCB.gpuStartTime
            let endGPU = completedCB.gpuEndTime
            if startGPU > 0, endGPU >= startGPU {
                gpuMs = (endGPU - startGPU) * 1000.0
            } else if completedCB.gpuStartTime > 0, completedCB.gpuEndTime >= completedCB.gpuStartTime {
                gpuMs = (completedCB.gpuEndTime - completedCB.gpuStartTime) * 1000.0
            } else {
                gpuMs = max(0, (ProcessInfo.processInfo.systemUptime - submitHostTime) * 1000.0)
            }
            self.stateLock.lock()
            self._lastInferenceMs = gpuMs
            if self.inFlightCommandBuffer === completedCB { self.inFlightCommandBuffer = nil }
            self.stateLock.unlock()
        }

        cachedPrevPts = prevPts
        cachedCurrPts = currPts
        cachedPrevTexID = prevTexID
        cachedCurrTexID = currTexID
        hasCachedPairFeatures = true
        return true
    }

    func reset() {
        cachedPrevPts = nil
        cachedCurrPts = nil
        cachedPrevTexID = nil
        cachedCurrTexID = nil
        hasCachedPairFeatures = false
        lastWasSceneCut = false
    }

    func teardown() {
        reset()
        stateLock.lock()
        compileGeneration &+= 1
        let pendingCB = inFlightCommandBuffer
        inFlightCommandBuffer = nil
        stateLock.unlock()

        if let pendingCB, pendingCB.status == .committed || pendingCB.status == .scheduled {
            pendingCB.waitUntilCompleted()
        }

        prevInputBuf = nil
        currInputBuf = nil
        prevFeatBuf = nil
        currFeatBuf = nil
        flowBuf = nil
        maskBuf = nil
        sceneCutBuf = nil
        timestepBufs = []
        bufPadWidth = 0
        bufPadHeight = 0

        stateLock.lock()
        compiledKey = nil
        compilingKey = nil
        failedKey = nil
        failedReason = nil
        compiledHandle = nil
        cachedWeightsURL = nil
        cachedWeights = nil
        _lastInferenceMs = 0
        stateLock.unlock()
    }

    // MARK: - Private Helpers

    private func matchesFrame(cachedPts: Double?, cachedTex: ObjectIdentifier?, pts: Double?, tex: ObjectIdentifier) -> Bool {
        if let pts, let cachedPts {
            return abs(pts - cachedPts) < 1e-4 && cachedTex == tex
        }
        return cachedTex == tex && pts == nil && cachedPts == nil
    }

    private func ensureBuffers(padWidth: Int, padHeight: Int) -> Bool {
        if bufPadWidth == padWidth, bufPadHeight == padHeight,
           prevInputBuf != nil, currInputBuf != nil,
           prevFeatBuf != nil, currFeatBuf != nil,
           flowBuf != nil, maskBuf != nil, sceneCutBuf != nil,
           timestepBufs.count == 3 {
            return true
        }
        let planeElems = padWidth * padHeight
        let f32Size = MemoryLayout<Float>.stride
        let imgBytes = 3 * planeElems * f32Size
        let featBytes = 4 * planeElems * f32Size
        let flowBytes = 4 * planeElems * f32Size
        let maskBytes = planeElems * f32Size

        guard let bPrevIn = device.makeBuffer(length: imgBytes, options: .storageModePrivate),
              let bCurrIn = device.makeBuffer(length: imgBytes, options: .storageModePrivate),
              let bPrevFeat = device.makeBuffer(length: featBytes, options: .storageModePrivate),
              let bCurrFeat = device.makeBuffer(length: featBytes, options: .storageModePrivate),
              let bFlow = device.makeBuffer(length: flowBytes, options: .storageModePrivate),
              let bMask = device.makeBuffer(length: maskBytes, options: .storageModePrivate),
              let bCut = device.makeBuffer(length: MemoryLayout<DKRIFESceneCutStats>.stride, options: .storageModeShared),
              let bTs0 = device.makeBuffer(length: f32Size, options: .storageModeShared),
              let bTs1 = device.makeBuffer(length: f32Size, options: .storageModeShared),
              let bTs2 = device.makeBuffer(length: f32Size, options: .storageModeShared) else {
            return false
        }
        memset(bCut.contents(), 0, MemoryLayout<DKRIFESceneCutStats>.stride)

        prevInputBuf = bPrevIn
        currInputBuf = bCurrIn
        prevFeatBuf = bPrevFeat
        currFeatBuf = bCurrFeat
        flowBuf = bFlow
        maskBuf = bMask
        sceneCutBuf = bCut
        timestepBufs = [bTs0, bTs1, bTs2]
        timestepSlot = 0
        bufPadWidth = padWidth
        bufPadHeight = padHeight
        reset()
        return true
    }

    private func dispatch2D(
        _ encoder: MTLComputeCommandEncoder,
        _ pipeline: MTLComputePipelineState,
        width: Int,
        height: Int,
        bind: () -> Void
    ) {
        encoder.setComputePipelineState(pipeline)
        bind()
        let tgW = min(16, max(1, pipeline.threadExecutionWidth))
        let maxT = min(256, pipeline.maxTotalThreadsPerThreadgroup)
        let tgH = max(1, min(16, maxT / tgW))
        let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
        let groups = MTLSize(
            width: (width + tgW - 1) / tgW,
            height: (height + tgH - 1) / tgH,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
    }
}

// MARK: - DKMetalLayerView RIFE State & Extension (keeps DKMetalLayerView.swift <= 800L)

internal struct DKRIFETelemetryComponents {
    var requestedEngine: DKSuperFrameEngineKind
    var activeEngine: DKSuperFrameEngineKind?
    var modelCompiled: Bool
    var lastInferenceMs: Double
    var fallbackReason: String?
}

internal struct DKRIFEEvaluation {
    var readyEngine: DKRIFEEngine?
    var requestedEngine: DKSuperFrameEngineKind
    var modelCompiled: Bool
    var fallbackReason: String?
}

/// Lock-guarded RIFE config/telemetry container plus render-thread `DKRIFEEngine` owner.
internal final class DKRIFELayerState {
    private let lock = NSLock()
    private var _requestedEngine: DKSuperFrameEngineKind = .opticalFlow
    private var _modelURL: URL?
    private var _activeEngine: DKSuperFrameEngineKind?
    private var _modelCompiled: Bool = false
    private var _lastInferenceMs: Double = 0
    private var _fallbackReason: String?

    /// Render-thread only (serialized by `DKMetalLayerView.renderLock`).
    var engine: DKRIFEEngine?

    var requestedEngine: DKSuperFrameEngineKind {
        get { lock.lock(); defer { lock.unlock() }; return _requestedEngine }
        set { lock.lock(); _requestedEngine = newValue; lock.unlock() }
    }

    var modelURL: URL? {
        get { lock.lock(); defer { lock.unlock() }; return _modelURL }
        set { lock.lock(); _modelURL = newValue; lock.unlock() }
    }

    func configSnapshot() -> (engine: DKSuperFrameEngineKind, modelURL: URL?) {
        lock.lock()
        defer { lock.unlock() }
        return (_requestedEngine, _modelURL)
    }

    func telemetrySnapshot() -> DKRIFETelemetryComponents {
        lock.lock()
        defer { lock.unlock() }
        return DKRIFETelemetryComponents(
            requestedEngine: _requestedEngine,
            activeEngine: _activeEngine,
            modelCompiled: _modelCompiled,
            lastInferenceMs: _lastInferenceMs,
            fallbackReason: _fallbackReason
        )
    }

    func recordTelemetry(
        activeEngine: DKSuperFrameEngineKind?,
        modelCompiled: Bool,
        lastInferenceMs: Double,
        fallbackReason: String?
    ) {
        lock.lock()
        _activeEngine = activeEngine
        _modelCompiled = modelCompiled
        _lastInferenceMs = lastInferenceMs
        _fallbackReason = fallbackReason
        lock.unlock()
    }

    func recordDirectFrameTelemetry(requestedMode: DKSuperFrameMode, device: MTLDevice?) {
        let cfg = configSnapshot()
        if requestedMode == .off || cfg.engine == .opticalFlow {
            recordTelemetry(activeEngine: nil, modelCompiled: false, lastInferenceMs: 0, fallbackReason: nil)
            return
        }
        guard let dev = device, DKSuperFrameCapability.isAISupported(device: dev) else {
            recordTelemetry(activeEngine: nil, modelCompiled: false, lastInferenceMs: 0, fallbackReason: "deviceUnsupported")
            return
        }
        guard let url = cfg.modelURL, FileManager.default.fileExists(atPath: url.path) else {
            recordTelemetry(activeEngine: nil, modelCompiled: false, lastInferenceMs: 0, fallbackReason: "modelNotLoaded")
            return
        }
        lock.lock()
        _activeEngine = nil
        lock.unlock()
    }

    /// Evaluates whether RIFE is ready for `(width, height, mode)` and kicks off async
    /// compilation on a background queue when needed. Called only under `renderLock`.
    func evaluateAndPrepare(
        device: MTLDevice?,
        width: Int,
        height: Int,
        mode: DKSuperFrameMode
    ) -> DKRIFEEvaluation {
        let cfg = configSnapshot()
        guard cfg.engine == .aiRIFE else {
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .opticalFlow, modelCompiled: false, fallbackReason: nil)
        }
        guard let dev = device, DKSuperFrameCapability.isAISupported(device: dev) else {
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "deviceUnsupported")
        }
        guard let url = cfg.modelURL, FileManager.default.fileExists(atPath: url.path) else {
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "modelNotLoaded")
        }

        if engine == nil || engine?.deviceRegistryID != dev.registryID {
            engine?.teardown()
            engine = DKRIFEEngine(device: dev)
        }
        guard let rife = engine else {
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "compileFailed")
        }

        rife.prepareAsync(modelURL: url, width: width, height: height, mode: mode)
        switch rife.status(forModelURL: url, width: width, height: height, mode: mode) {
        case .ready:
            return DKRIFEEvaluation(readyEngine: rife, requestedEngine: .aiRIFE, modelCompiled: true, fallbackReason: nil)
        case .compiling:
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "compiling")
        case .failed:
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "compileFailed")
        case .idle:
            return DKRIFEEvaluation(readyEngine: nil, requestedEngine: .aiRIFE, modelCompiled: false, fallbackReason: "modelNotLoaded")
        }
    }

    func reset() {
        engine?.reset()
    }

    func teardown() {
        engine?.teardown()
        engine = nil
        recordTelemetry(activeEngine: nil, modelCompiled: false, lastInferenceMs: 0, fallbackReason: nil)
    }
}

extension DKMetalLayerView {
    public var superFrameEngineKind: DKSuperFrameEngineKind {
        get { rifeState.requestedEngine }
        set {
            let oldValue = rifeState.requestedEngine
            guard oldValue != newValue else { return }
            rifeState.requestedEngine = newValue
            // Optical-flow pyramids are skipped while RIFE is compiled & active, so switching
            // back from `.aiRIFE` to `.opticalFlow` resets history to rebuild pyramids cleanly.
            if oldValue == .aiRIFE && newValue == .opticalFlow {
                resetSuperFrameHistory()
            }
            requestRedraw()
        }
    }

    public var rifeModelURL: URL? {
        get { rifeState.modelURL }
        set {
            let oldValue = rifeState.modelURL
            guard oldValue != newValue else { return }
            rifeState.modelURL = newValue
            if newValue == nil && oldValue != nil {
                resetSuperFrameHistory()
            }
            requestRedraw()
        }
    }

    public func setSuperFrameEngine(_ kind: DKSuperFrameEngineKind) {
        self.superFrameEngineKind = kind
    }

    public func setRIFEModelURL(_ url: URL?) {
        self.rifeModelURL = url
    }
}
