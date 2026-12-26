import Metal

/// Static capability check for whether the current device can run Super Frame
/// (frame interpolation / MCFI) at all.
public enum DKSuperFrameCapability {

    private static let lock = NSLock()
    private static var cache: [UInt64: Bool] = [:]

    /// Returns whether `device` can run Super Frame synthesis.
    ///
    /// Requires `.mac2` GPU family and at least 512MB of recommended working set, since
    /// the engine allocates full-resolution RGBA16F history + synthesis targets and a
    /// 4-level perceptual YCbCr optical-flow pyramid per stream.
    public static func isSupported(device: MTLDevice) -> Bool {
        let key = device.registryID

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let familyOK = device.supportsFamily(.mac2)
        let memoryOK = device.recommendedMaxWorkingSetSize >= 512 * 1024 * 1024
        let result = familyOK && memoryOK

        lock.lock()
        cache[key] = result
        lock.unlock()

        return result
    }

    /// Convenience check against `MTLCreateSystemDefaultDevice()`.
    public static func isDefaultDeviceSupported() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return isSupported(device: dev)
    }
}

/// Owns the GPU resources and compiled compute pipelines for 4-level coarse-to-fine
/// perceptual YCbCr bidirectional optical-flow Super Frame (MCFI) synthesis: prev/curr
/// linear P3 history, 4-level feature & flow pyramids, post-flow scene-cut gate, direct
/// L0->L0 Softmax splat buffer, layer-blocked occlusion weights, and image-guided smooth flow.
///
/// Not thread-safe by itself -- callers serialize access via `renderLock`.
internal final class DKSuperFrameEngine {

    let deviceRegistryID: UInt64

    private let device: MTLDevice

    private let pipelineExtractFeatures: MTLComputePipelineState
    private let pipelineDownsample: MTLComputePipelineState
    private let pipelineSceneCutDetect: MTLComputePipelineState
    private let pipelineEstimateFlow: MTLComputePipelineState
    private let pipelineSmoothFlow: MTLComputePipelineState
    private let pipelineComputeOcclusion: MTLComputePipelineState
    private let pipelineClearSplat: MTLComputePipelineState
    private let pipelineSplatAlpha: MTLComputePipelineState
    private let pipelineResolveAlpha: MTLComputePipelineState
    private let pipelineSmoothAlpha: MTLComputePipelineState
    private let pipelineSynthesize: MTLComputePipelineState

    // Full-resolution linear Display P3 history & synthesis textures (.rgba16Float).
    private var prevRGBA: MTLTexture?
    private var currRGBA: MTLTexture?
    private var synthRGBA: MTLTexture?

    // 4-level perceptual YCbCr feature pyramids (.rgba8Unorm): L0 -> L1 -> L2 -> L3 + 64x36.
    private var prevFeatL0: MTLTexture?
    private var currFeatL0: MTLTexture?
    private var prevFeatL1: MTLTexture?
    private var currFeatL1: MTLTexture?
    private var prevFeatL2: MTLTexture?
    private var currFeatL2: MTLTexture?
    private var prevFeatL3: MTLTexture?
    private var currFeatL3: MTLTexture?
    private var prevSmall64x36: MTLTexture?
    private var currSmall64x36: MTLTexture?

    // 4-level bidirectional optical-flow textures (.rg16Float) + smoothed ping-pong pairs.
    private var fwdFlowL3: MTLTexture?
    private var fwdFlowL3Smooth: MTLTexture?
    private var fwdFlowL2: MTLTexture?
    private var fwdFlowL2Smooth: MTLTexture?
    private var fwdFlowL1: MTLTexture?
    private var fwdFlowL1Smooth: MTLTexture?
    private var fwdFlowL0: MTLTexture?
    private var fwdFlowL0Smooth: MTLTexture?

    private var bwdFlowL3: MTLTexture?
    private var bwdFlowL3Smooth: MTLTexture?
    private var bwdFlowL2: MTLTexture?
    private var bwdFlowL2Smooth: MTLTexture?
    private var bwdFlowL1: MTLTexture?
    private var bwdFlowL1Smooth: MTLTexture?
    private var bwdFlowL0: MTLTexture?
    private var bwdFlowL0Smooth: MTLTexture?

    // Occlusion & photo-error map (.rgba16Float), direct L0 3-channel int32 atomic-sum splat
    // buffer, and intermediate-time `t = alpha` ping-pong flow/weight textures.
    private var occlusionTex: MTLTexture?
    private var splatBuffer: MTLBuffer?
    private var alphaFlowTex: MTLTexture?
    private var alphaFlowSmoothTex: MTLTexture?
    private var alphaWeightTex: MTLTexture?
    private var alphaWeightSmoothTex: MTLTexture?

    private var sceneCutBuffer: MTLBuffer?

    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var configuredMode: DKSuperFrameMode = .off
    private var l0Width: Int = 0
    private var l0Height: Int = 0
    private var l1Width: Int = 0
    private var l1Height: Int = 0
    private var l2Width: Int = 0
    private var l2Height: Int = 0
    private var l3Width: Int = 0
    private var l3Height: Int = 0

    private var validFrameCount: Int = 0
    private(set) var prevFramePts: Double?
    private(set) var currFramePts: Double?

    // Lifetime counters for honest telemetry -- promoted only once the owning command
    // buffer passes every failure guard and reaches `commit()`.
    private(set) var sourceFrameCount: UInt64 = 0
    private(set) var flowDispatchCount: UInt64 = 0
    private(set) var synthFrameCount: UInt64 = 0
    private(set) var sceneCutCount: UInt64 = 0
    private var sceneCutBufferHasData = false

    private var pendingSourceFrameValid = false
    private var pendingFlowDispatch = false
    private var pendingSceneCutHit = false
    private var pendingSynthDispatch = false

    private static let smallFeatW = 64
    private static let smallFeatH = 36

    var hasValidPair: Bool { validFrameCount >= 2 }

    var previousFrameTexture: MTLTexture? { prevRGBA }
    var currentFrameTexture: MTLTexture? { currRGBA }
    var synthesizedTexture: MTLTexture? { synthRGBA }

    /// Exact sum of all currently-allocated history, pyramid, flow, splat, and synthesis bytes.
    var allocatedHistoryBytes: Int {
        guard targetWidth > 0, targetHeight > 0 else { return 0 }
        let rgbaBytes = 3 * targetWidth * targetHeight * 8
        let featPixels = l0Width * l0Height + l1Width * l1Height + l2Width * l2Height
                       + l3Width * l3Height + Self.smallFeatW * Self.smallFeatH
        let featBytes = 2 * featPixels * 4
        let flowPixels = l0Width * l0Height + l1Width * l1Height + l2Width * l2Height + l3Width * l3Height
        let flowBytes = 4 * flowPixels * 4
        let alphaBytes = l0Width * l0Height * (8 + 8 + 16)
        let splatBytes = 3 * l0Width * l0Height * MemoryLayout<Int32>.stride
        return rgbaBytes + featBytes + flowBytes + alphaBytes + splatBytes
    }

    init?(device: MTLDevice) {
        self.device = device
        self.deviceRegistryID = device.registryID

        guard let library = try? device.makeLibrary(source: DKSuperFrameShaders.shaderSource, options: nil) else {
            return nil
        }

        func makePipeline(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }

        guard
            let extractFeat = makePipeline("sf_extract_features"),
            let downsample = makePipeline("sf_downsample_features"),
            let sceneCutDetect = makePipeline("sf_scenecut_detect"),
            let estimateFlow = makePipeline("sf_estimate_flow_level"),
            let smoothFlow = makePipeline("sf_smooth_flow_level"),
            let computeOcclusion = makePipeline("sf_compute_occlusion"),
            let clearSplat = makePipeline("sf_clear_splat"),
            let splatAlpha = makePipeline("sf_splat_flow_alpha"),
            let resolveAlpha = makePipeline("sf_resolve_alpha_flow"),
            let smoothAlpha = makePipeline("sf_smooth_alpha_flow"),
            let synthesize = makePipeline("sf_synthesize_mcfi")
        else {
            return nil
        }

        self.pipelineExtractFeatures = extractFeat
        self.pipelineDownsample = downsample
        self.pipelineSceneCutDetect = sceneCutDetect
        self.pipelineEstimateFlow = estimateFlow
        self.pipelineSmoothFlow = smoothFlow
        self.pipelineComputeOcclusion = computeOcclusion
        self.pipelineClearSplat = clearSplat
        self.pipelineSplatAlpha = splatAlpha
        self.pipelineResolveAlpha = resolveAlpha
        self.pipelineSmoothAlpha = smoothAlpha
        self.pipelineSynthesize = synthesize
    }

    // MARK: - Resource (re)allocation

    /// Allocates (or reallocates on size/tier change) all private GPU targets for the given
    /// full video resolution and Super Frame quality tier.
    func ensureTargets(width: Int, height: Int, mode: DKSuperFrameMode = .fps120) -> Bool {
        guard width > 0, height > 0 else { return false }
        let targetLongEdge = Self.pyramidLongEdge(videoWidth: width, videoHeight: height, mode: mode)
        let (newL0W, newL0H) = Self.aspectMatchedSize(videoWidth: width, videoHeight: height, maxLongEdge: targetLongEdge)
        if width == targetWidth, height == targetHeight,
           newL0W == l0Width, newL0H == l0Height,
           prevRGBA != nil, currRGBA != nil, synthRGBA != nil {
            configuredMode = mode
            return true
        }

        let newL1W = max(32, (newL0W + 1) / 2)
        let newL1H = max(32, (newL0H + 1) / 2)
        let newL2W = max(24, (newL1W + 1) / 2)
        let newL2H = max(16, (newL1H + 1) / 2)
        let newL3W = max(16, (newL2W + 1) / 2)
        let newL3H = max(12, (newL2H + 1) / 2)

        func makeRGBA16F(_ w: Int, _ h: Int, renderTarget: Bool = true) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = renderTarget ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)
        }

        func makeRGBA8(_ w: Int, _ h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)
        }

        func makeRG16F(_ w: Int, _ h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)
        }

        guard
            let newPrevRGBA = makeRGBA16F(width, height),
            let newCurrRGBA = makeRGBA16F(width, height),
            let newSynthRGBA = makeRGBA16F(width, height),
            let newPrevL0 = makeRGBA8(newL0W, newL0H),
            let newCurrL0 = makeRGBA8(newL0W, newL0H),
            let newPrevL1 = makeRGBA8(newL1W, newL1H),
            let newCurrL1 = makeRGBA8(newL1W, newL1H),
            let newPrevL2 = makeRGBA8(newL2W, newL2H),
            let newCurrL2 = makeRGBA8(newL2W, newL2H),
            let newPrevL3 = makeRGBA8(newL3W, newL3H),
            let newCurrL3 = makeRGBA8(newL3W, newL3H),
            let newPrevSmall = makeRGBA8(Self.smallFeatW, Self.smallFeatH),
            let newCurrSmall = makeRGBA8(Self.smallFeatW, Self.smallFeatH),
            let newFwdL3 = makeRG16F(newL3W, newL3H),
            let newFwdL3S = makeRG16F(newL3W, newL3H),
            let newFwdL2 = makeRG16F(newL2W, newL2H),
            let newFwdL2S = makeRG16F(newL2W, newL2H),
            let newFwdL1 = makeRG16F(newL1W, newL1H),
            let newFwdL1S = makeRG16F(newL1W, newL1H),
            let newFwdL0 = makeRG16F(newL0W, newL0H),
            let newFwdL0S = makeRG16F(newL0W, newL0H),
            let newBwdL3 = makeRG16F(newL3W, newL3H),
            let newBwdL3S = makeRG16F(newL3W, newL3H),
            let newBwdL2 = makeRG16F(newL2W, newL2H),
            let newBwdL2S = makeRG16F(newL2W, newL2H),
            let newBwdL1 = makeRG16F(newL1W, newL1H),
            let newBwdL1S = makeRG16F(newL1W, newL1H),
            let newBwdL0 = makeRG16F(newL0W, newL0H),
            let newBwdL0S = makeRG16F(newL0W, newL0H),
            let newOcc = makeRGBA16F(newL0W, newL0H, renderTarget: false),
            let newAlphaFlow = makeRG16F(newL0W, newL0H),
            let newAlphaFlowS = makeRG16F(newL0W, newL0H),
            let newAlphaWeight = makeRGBA16F(newL0W, newL0H, renderTarget: false),
            let newAlphaWeightS = makeRGBA16F(newL0W, newL0H, renderTarget: false),
            let newSplatBuf = device.makeBuffer(
                length: 3 * newL0W * newL0H * MemoryLayout<Int32>.stride, options: .storageModePrivate),
            let newSceneCutBuffer = device.makeBuffer(
                length: MemoryLayout<DKSuperFrameSceneCutStats>.stride, options: .storageModeShared)
        else {
            return false
        }

        targetWidth = width
        targetHeight = height
        configuredMode = mode
        l0Width = newL0W; l0Height = newL0H
        l1Width = newL1W; l1Height = newL1H
        l2Width = newL2W; l2Height = newL2H
        l3Width = newL3W; l3Height = newL3H

        prevRGBA = newPrevRGBA
        currRGBA = newCurrRGBA
        synthRGBA = newSynthRGBA
        prevFeatL0 = newPrevL0; currFeatL0 = newCurrL0
        prevFeatL1 = newPrevL1; currFeatL1 = newCurrL1
        prevFeatL2 = newPrevL2; currFeatL2 = newCurrL2
        prevFeatL3 = newPrevL3; currFeatL3 = newCurrL3
        prevSmall64x36 = newPrevSmall; currSmall64x36 = newCurrSmall

        fwdFlowL3 = newFwdL3; fwdFlowL3Smooth = newFwdL3S
        fwdFlowL2 = newFwdL2; fwdFlowL2Smooth = newFwdL2S
        fwdFlowL1 = newFwdL1; fwdFlowL1Smooth = newFwdL1S
        fwdFlowL0 = newFwdL0; fwdFlowL0Smooth = newFwdL0S

        bwdFlowL3 = newBwdL3; bwdFlowL3Smooth = newBwdL3S
        bwdFlowL2 = newBwdL2; bwdFlowL2Smooth = newBwdL2S
        bwdFlowL1 = newBwdL1; bwdFlowL1Smooth = newBwdL1S
        bwdFlowL0 = newBwdL0; bwdFlowL0Smooth = newBwdL0S

        occlusionTex = newOcc
        alphaFlowTex = newAlphaFlow
        alphaFlowSmoothTex = newAlphaFlowS
        alphaWeightTex = newAlphaWeight
        alphaWeightSmoothTex = newAlphaWeightS
        splatBuffer = newSplatBuf
        sceneCutBuffer = newSceneCutBuffer
        validFrameCount = 0
        prevFramePts = nil
        currFramePts = nil
        sceneCutBufferHasData = false

        return true
    }

    /// `true` iff `currRGBA` already holds a valid ingested frame matching `pts`.
    func hasCurrentFrame(atPts pts: Double) -> Bool {
        guard validFrameCount >= 1, let cPts = currFramePts else { return false }
        return abs(cPts - pts) < 1e-4
    }

    /// Swaps prev/curr history slots so the incoming decoded source frame renders into
    /// `currRGBA` while the previous `currRGBA` becomes `prevRGBA`.
    func advanceHistorySlot() {
        swap(&prevRGBA, &currRGBA)
        swap(&prevFeatL0, &currFeatL0)
        swap(&prevFeatL1, &currFeatL1)
        swap(&prevFeatL2, &currFeatL2)
        swap(&prevFeatL3, &currFeatL3)
        swap(&prevSmall64x36, &currSmall64x36)
        swap(&prevFramePts, &currFramePts)
    }

    /// Marks that a real frame has been rendered into `currRGBA`.
    func markCurrentFrameValid(pts: Double? = nil) {
        if validFrameCount < 2 {
            validFrameCount += 1
        }
        currFramePts = pts
        pendingSourceFrameValid = true
    }

    /// Extracts only the 4-level perceptual YCbCr feature pyramid + 64x36 thumbnail for
    /// `currRGBA` without running optical flow (used when seeding `prevRGBA` on a cold
    /// lookahead pair before ingesting the future target frame into `currRGBA`).
    func encodeFeatureExtractionOnly(commandBuffer: MTLCommandBuffer) {
        guard let currRGBA, let currFeatL0, let currFeatL1, let currFeatL2, let currFeatL3, let currSmall64x36,
              let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.label = "sf_extract_features"
        encodeFeaturePyramid(enc: enc, rgba: currRGBA, l0: currFeatL0, l1: currFeatL1, l2: currFeatL2, l3: currFeatL3, small: currSmall64x36)
        enc.endEncoding()
    }

    // MARK: - Encoding

    /// Builds the 4-level perceptual YCbCr feature pyramid for `currRGBA`, and once a valid
    /// `(prev, curr)` pair exists, runs 4-level coarse-to-fine bidirectional optical flow,
    /// occlusion estimation, and the post-flow two-stage scene-cut gate in a single compute encoder.
    func encodeFlowAnalysis(commandBuffer: MTLCommandBuffer, mode: DKSuperFrameMode) {
        guard let currRGBA, let currFeatL0, let currFeatL1, let currFeatL2, let currFeatL3, let currSmall64x36,
              let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        enc.label = "sf_flow_analysis"
        encodeFeaturePyramid(enc: enc, rgba: currRGBA, l0: currFeatL0, l1: currFeatL1, l2: currFeatL2, l3: currFeatL3, small: currSmall64x36)

        guard hasValidPair,
              let prevFeatL0, let prevFeatL1, let prevFeatL2, let prevFeatL3, let prevSmall64x36,
              let fwdFlowL3, let fwdFlowL3Smooth, let fwdFlowL2, let fwdFlowL2Smooth,
              let fwdFlowL1, let fwdFlowL1Smooth, let fwdFlowL0, let fwdFlowL0Smooth,
              let bwdFlowL3, let bwdFlowL3Smooth, let bwdFlowL2, let bwdFlowL2Smooth,
              let bwdFlowL1, let bwdFlowL1Smooth, let bwdFlowL0, let bwdFlowL0Smooth,
              let occlusionTex, let sceneCutBuffer
        else {
            enc.endEncoding()
            return
        }

        if sceneCutBufferHasData {
            let prevCut = sceneCutBuffer.contents().load(as: DKSuperFrameSceneCutStats.self)
            if prevCut.isCut != 0 { pendingSceneCutHit = true }
        }
        pendingFlowDispatch = true

        // Both 60 fps and 120 fps run full high-precision optical flow (60 fps has 2x frame
        // budget and runs synthesis half as often, so it never needs lower-precision flow).
        let coarseRadius: Int32 = 11

        // 1. 4-level coarse-to-fine forward flow (prev -> curr, +v).
        encodeFlowPyramid(
            enc: enc, mode: mode, coarseRadius: coarseRadius,
            srcL3: prevFeatL3, dstL3: currFeatL3, flowL3: fwdFlowL3, flowL3Smooth: fwdFlowL3Smooth,
            srcL2: prevFeatL2, dstL2: currFeatL2, flowL2: fwdFlowL2, flowL2Smooth: fwdFlowL2Smooth,
            srcL1: prevFeatL1, dstL1: currFeatL1, flowL1: fwdFlowL1, flowL1Smooth: fwdFlowL1Smooth,
            srcL0: prevFeatL0, dstL0: currFeatL0, flowL0: fwdFlowL0, flowL0Smooth: fwdFlowL0Smooth
        )

        // 2. 4-level coarse-to-fine backward flow (curr -> prev, -v).
        encodeFlowPyramid(
            enc: enc, mode: mode, coarseRadius: coarseRadius,
            srcL3: currFeatL3, dstL3: prevFeatL3, flowL3: bwdFlowL3, flowL3Smooth: bwdFlowL3Smooth,
            srcL2: currFeatL2, dstL2: prevFeatL2, flowL2: bwdFlowL2, flowL2Smooth: bwdFlowL2Smooth,
            srcL1: currFeatL1, dstL1: prevFeatL1, flowL1: bwdFlowL1, flowL1Smooth: bwdFlowL1Smooth,
            srcL0: currFeatL0, dstL0: prevFeatL0, flowL0: bwdFlowL0, flowL0Smooth: bwdFlowL0Smooth
        )

        // 3. Bidirectional consistency + 5-tap photometric residual map at L0.
        dispatch2D(enc, pipelineComputeOcclusion, width: l0Width, height: l0Height) {
            enc.setTexture(fwdFlowL0Smooth, index: 0)
            enc.setTexture(bwdFlowL0Smooth, index: 1)
            enc.setTexture(prevFeatL0, index: 2)
            enc.setTexture(currFeatL0, index: 3)
            enc.setTexture(occlusionTex, index: 4)
        }

        // 4. Two-stage post-flow scene-cut & global flow-quality gate.
        var cutUniforms = makeUniforms(alpha: 0, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 0, hasCoarse: 0)
        enc.setComputePipelineState(pipelineSceneCutDetect)
        enc.setTexture(prevSmall64x36, index: 0)
        enc.setTexture(currSmall64x36, index: 1)
        enc.setTexture(prevFeatL1, index: 2)
        enc.setTexture(currFeatL1, index: 3)
        enc.setTexture(occlusionTex, index: 4)
        enc.setTexture(fwdFlowL0Smooth, index: 5)
        enc.setBuffer(sceneCutBuffer, offset: 0, index: 0)
        enc.setBytes(&cutUniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 1)
        enc.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        sceneCutBufferHasData = true

        enc.endEncoding()
    }

    /// Projects optical flow to intermediate time `t = alpha` via direct L0->L0 Softmax Splatting,
    /// fills disoccluded wakes with layer-repelled background flow, runs 2-pass image-guided
    /// diffusion, and synthesizes the full-resolution linear Display P3 frame in one encoder.
    func encodeSynthesize(commandBuffer: MTLCommandBuffer, alpha: Float, mode: DKSuperFrameMode, cutSnapAlpha: Float = 0.5) -> (texture: MTLTexture, synthesized: Bool)? {
        guard let currRGBA else { return nil }
        guard hasValidPair,
              let prevRGBA, let synthRGBA,
              let prevFeatL0, let currFeatL0,
              let fwdFlowL0Smooth, let bwdFlowL0Smooth, let occlusionTex,
              let splatBuffer, let alphaFlowTex, let alphaFlowSmoothTex,
              let alphaWeightTex, let alphaWeightSmoothTex,
              let sceneCutBuffer
        else {
            return (currRGBA, false)
        }

        if alpha <= 0.01 { return (prevRGBA, false) }
        if alpha >= 0.99 { return (currRGBA, false) }

        guard let enc = commandBuffer.makeComputeCommandEncoder() else {
            return (currRGBA, false)
        }
        enc.label = "sf_synthesize"

        var uniforms = makeUniforms(alpha: alpha, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 1, hasCoarse: 0, cutSnapAlpha: cutSnapAlpha)

        // 1. Clear 3-channel L0 atomic-sum splat buffer.
        enc.setComputePipelineState(pipelineClearSplat)
        enc.setBuffer(splatBuffer, offset: 0, index: 0)
        enc.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 1)
        let splatCount = l0Width * l0Height * 3
        let clearTG = min(256, pipelineClearSplat.maxTotalThreadsPerThreadgroup)
        enc.dispatchThreadgroups(
            MTLSize(width: (splatCount + clearTG - 1) / clearTG, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: clearTG, height: 1, depth: 1))

        // 2. Direct L0 -> L0 Softmax Splatting to `t = alpha`.
        dispatch2D(enc, pipelineSplatAlpha, width: l0Width, height: l0Height) {
            enc.setTexture(fwdFlowL0Smooth, index: 0)
            enc.setTexture(bwdFlowL0Smooth, index: 1)
            enc.setTexture(occlusionTex, index: 2)
            enc.setBuffer(splatBuffer, offset: 0, index: 0)
            enc.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 1)
        }

        // 3. Continuous splat resolution + occluder-repelled wake fill + layer-blocked weights -> Smooth slot.
        dispatch2D(enc, pipelineResolveAlpha, width: l0Width, height: l0Height) {
            enc.setTexture(prevFeatL0, index: 0)
            enc.setTexture(currFeatL0, index: 1)
            enc.setTexture(fwdFlowL0Smooth, index: 2)
            enc.setTexture(bwdFlowL0Smooth, index: 3)
            enc.setTexture(occlusionTex, index: 4)
            enc.setTexture(alphaFlowSmoothTex, index: 5)
            enc.setTexture(alphaWeightSmoothTex, index: 6)
            enc.setBuffer(splatBuffer, offset: 0, index: 0)
            enc.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 1)
        }

        // 4. 2-pass image-guided diffusion on intermediate flow & weights:
        //    Pass 1 (5x5, hasCoarse=0): Smooth -> Raw; Pass 2 (3x3 + strain01, hasCoarse=1): Raw -> Smooth.
        var uSmoothA = makeUniforms(alpha: alpha, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 1, hasCoarse: 0)
        dispatch2D(enc, pipelineSmoothAlpha, width: l0Width, height: l0Height) {
            enc.setTexture(alphaFlowSmoothTex, index: 0)
            enc.setTexture(alphaWeightSmoothTex, index: 1)
            enc.setTexture(alphaFlowTex, index: 2)
            enc.setTexture(alphaWeightTex, index: 3)
            enc.setBytes(&uSmoothA, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var uSmoothB = makeUniforms(alpha: alpha, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 1, hasCoarse: 1)
        dispatch2D(enc, pipelineSmoothAlpha, width: l0Width, height: l0Height) {
            enc.setTexture(alphaFlowTex, index: 0)
            enc.setTexture(alphaWeightTex, index: 1)
            enc.setTexture(alphaFlowSmoothTex, index: 2)
            enc.setTexture(alphaWeightSmoothTex, index: 3)
            enc.setBytes(&uSmoothB, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }

        // 5. Full-resolution linear Display P3 MCFI synthesis.
        dispatch2D(enc, pipelineSynthesize, width: targetWidth, height: targetHeight) {
            enc.setTexture(prevRGBA, index: 0)
            enc.setTexture(currRGBA, index: 1)
            enc.setTexture(alphaFlowSmoothTex, index: 2)
            enc.setTexture(alphaWeightSmoothTex, index: 3)
            enc.setTexture(synthRGBA, index: 4)
            enc.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
            enc.setBuffer(sceneCutBuffer, offset: 0, index: 1)
        }

        enc.endEncoding()
        pendingSynthDispatch = true
        return (synthRGBA, true)
    }

    /// Reads the most recently completed scene-cut & flow-quality stats from shared GPU memory.
    func latestSceneCutStats() -> DKSuperFrameSceneCutStats? {
        guard sceneCutBufferHasData, let sceneCutBuffer else { return nil }
        return sceneCutBuffer.contents().load(as: DKSuperFrameSceneCutStats.self)
    }

    func commitPendingTelemetry() {
        if pendingSourceFrameValid { sourceFrameCount &+= 1 }
        if pendingFlowDispatch { flowDispatchCount &+= 1 }
        if pendingSceneCutHit { sceneCutCount &+= 1 }
        if pendingSynthDispatch { synthFrameCount &+= 1 }
        discardPendingTelemetry()
    }

    func recordExternalSynthesis(sceneCut: Bool) {
        synthFrameCount &+= 1
        if sceneCut { sceneCutCount &+= 1 }
    }

    func discardPendingTelemetry() {
        pendingSourceFrameValid = false
        pendingFlowDispatch = false
        pendingSceneCutHit = false
        pendingSynthDispatch = false
    }

    // MARK: - Lifecycle

    func reset() {
        validFrameCount = 0
        prevFramePts = nil
        currFramePts = nil
        sceneCutBufferHasData = false
        discardPendingTelemetry()
    }

    func teardown() {
        prevRGBA = nil; currRGBA = nil; synthRGBA = nil
        prevFeatL0 = nil; currFeatL0 = nil
        prevFeatL1 = nil; currFeatL1 = nil
        prevFeatL2 = nil; currFeatL2 = nil
        prevFeatL3 = nil; currFeatL3 = nil
        prevSmall64x36 = nil; currSmall64x36 = nil
        fwdFlowL3 = nil; fwdFlowL3Smooth = nil
        fwdFlowL2 = nil; fwdFlowL2Smooth = nil
        fwdFlowL1 = nil; fwdFlowL1Smooth = nil
        fwdFlowL0 = nil; fwdFlowL0Smooth = nil
        bwdFlowL3 = nil; bwdFlowL3Smooth = nil
        bwdFlowL2 = nil; bwdFlowL2Smooth = nil
        bwdFlowL1 = nil; bwdFlowL1Smooth = nil
        bwdFlowL0 = nil; bwdFlowL0Smooth = nil
        occlusionTex = nil
        alphaFlowTex = nil; alphaFlowSmoothTex = nil
        alphaWeightTex = nil; alphaWeightSmoothTex = nil
        splatBuffer = nil; sceneCutBuffer = nil
        validFrameCount = 0
        prevFramePts = nil
        currFramePts = nil
        sceneCutBufferHasData = false
        targetWidth = 0; targetHeight = 0
        l0Width = 0; l0Height = 0
        l1Width = 0; l1Height = 0
        l2Width = 0; l2Height = 0
        l3Width = 0; l3Height = 0
    }

    // MARK: - Private helpers

    private func encodeFlowPyramid(
        enc: MTLComputeCommandEncoder,
        mode: DKSuperFrameMode,
        coarseRadius: Int32,
        srcL3: MTLTexture, dstL3: MTLTexture, flowL3: MTLTexture, flowL3Smooth: MTLTexture,
        srcL2: MTLTexture, dstL2: MTLTexture, flowL2: MTLTexture, flowL2Smooth: MTLTexture,
        srcL1: MTLTexture, dstL1: MTLTexture, flowL1: MTLTexture, flowL1Smooth: MTLTexture,
        srcL0: MTLTexture, dstL0: MTLTexture, flowL0: MTLTexture, flowL0Smooth: MTLTexture
    ) {
        // L3: global stride-1 sweep + 1x color-gated median/diffusion smooth.
        var uL3 = makeUniforms(alpha: 0, mode: mode, flowW: l3Width, flowH: l3Height, searchRadius: coarseRadius, hasCoarse: 0)
        dispatch2D(enc, pipelineEstimateFlow, width: l3Width, height: l3Height) {
            enc.setTexture(srcL3, index: 0)
            enc.setTexture(dstL3, index: 1)
            enc.setTexture(flowL3Smooth, index: 2)
            enc.setTexture(flowL3, index: 3)
            enc.setBytes(&uL3, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var sMed = makeUniforms(alpha: 0, mode: mode, flowW: l3Width, flowH: l3Height, searchRadius: 0, hasCoarse: 1)
        dispatch2D(enc, pipelineSmoothFlow, width: l3Width, height: l3Height) {
            enc.setTexture(flowL3, index: 0)
            enc.setTexture(srcL3, index: 1)
            enc.setTexture(flowL3Smooth, index: 2)
            enc.setBytes(&sMed, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }

        // L2: refine from L3 into Smooth slot, then EXACTLY 2 passes (Smooth->Raw->Smooth).
        var uL2 = makeUniforms(alpha: 0, mode: mode, flowW: l2Width, flowH: l2Height, searchRadius: 2, hasCoarse: 1)
        dispatch2D(enc, pipelineEstimateFlow, width: l2Width, height: l2Height) {
            enc.setTexture(srcL2, index: 0)
            enc.setTexture(dstL2, index: 1)
            enc.setTexture(flowL3Smooth, index: 2)
            enc.setTexture(flowL2Smooth, index: 3)
            enc.setBytes(&uL2, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var sL2A = makeUniforms(alpha: 0, mode: mode, flowW: l2Width, flowH: l2Height, searchRadius: 0, hasCoarse: 1)
        dispatch2D(enc, pipelineSmoothFlow, width: l2Width, height: l2Height) {
            enc.setTexture(flowL2Smooth, index: 0)
            enc.setTexture(srcL2, index: 1)
            enc.setTexture(flowL2, index: 2)
            enc.setBytes(&sL2A, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var sL2B = makeUniforms(alpha: 0, mode: mode, flowW: l2Width, flowH: l2Height, searchRadius: 0, hasCoarse: 0)
        dispatch2D(enc, pipelineSmoothFlow, width: l2Width, height: l2Height) {
            enc.setTexture(flowL2, index: 0)
            enc.setTexture(srcL2, index: 1)
            enc.setTexture(flowL2Smooth, index: 2)
            enc.setBytes(&sL2B, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }

        // L1: refine from L2 + 1x image-guided diffusion smooth.
        var uL1 = makeUniforms(alpha: 0, mode: mode, flowW: l1Width, flowH: l1Height, searchRadius: 1, hasCoarse: 1)
        dispatch2D(enc, pipelineEstimateFlow, width: l1Width, height: l1Height) {
            enc.setTexture(srcL1, index: 0)
            enc.setTexture(dstL1, index: 1)
            enc.setTexture(flowL2Smooth, index: 2)
            enc.setTexture(flowL1, index: 3)
            enc.setBytes(&uL1, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var sL1 = makeUniforms(alpha: 0, mode: mode, flowW: l1Width, flowH: l1Height, searchRadius: 0, hasCoarse: 0)
        dispatch2D(enc, pipelineSmoothFlow, width: l1Width, height: l1Height) {
            enc.setTexture(flowL1, index: 0)
            enc.setTexture(srcL1, index: 1)
            enc.setTexture(flowL1Smooth, index: 2)
            enc.setBytes(&sL1, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }

        // L0: fast single-pass 3x3 refine (hasCoarse=2) into Smooth slot, then EXACTLY 2 diffusion passes.
        var uL0 = makeUniforms(alpha: 0, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 1, hasCoarse: 2)
        dispatch2D(enc, pipelineEstimateFlow, width: l0Width, height: l0Height) {
            enc.setTexture(srcL0, index: 0)
            enc.setTexture(dstL0, index: 1)
            enc.setTexture(flowL1Smooth, index: 2)
            enc.setTexture(flowL0Smooth, index: 3)
            enc.setBytes(&uL0, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        var sL0 = makeUniforms(alpha: 0, mode: mode, flowW: l0Width, flowH: l0Height, searchRadius: 0, hasCoarse: 0)
        dispatch2D(enc, pipelineSmoothFlow, width: l0Width, height: l0Height) {
            enc.setTexture(flowL0Smooth, index: 0)
            enc.setTexture(srcL0, index: 1)
            enc.setTexture(flowL0, index: 2)
            enc.setBytes(&sL0, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
        dispatch2D(enc, pipelineSmoothFlow, width: l0Width, height: l0Height) {
            enc.setTexture(flowL0, index: 0)
            enc.setTexture(srcL0, index: 1)
            enc.setTexture(flowL0Smooth, index: 2)
            enc.setBytes(&sL0, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        }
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
            depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
    }

    private func encodeFeaturePyramid(
        enc: MTLComputeCommandEncoder,
        rgba: MTLTexture, l0: MTLTexture, l1: MTLTexture, l2: MTLTexture, l3: MTLTexture, small: MTLTexture
    ) {
        dispatch2D(enc, pipelineExtractFeatures, width: l0Width, height: l0Height) {
            enc.setTexture(rgba, index: 0); enc.setTexture(l0, index: 1)
        }
        dispatch2D(enc, pipelineDownsample, width: l1Width, height: l1Height) {
            enc.setTexture(l0, index: 0); enc.setTexture(l1, index: 1)
        }
        dispatch2D(enc, pipelineDownsample, width: l2Width, height: l2Height) {
            enc.setTexture(l1, index: 0); enc.setTexture(l2, index: 1)
        }
        dispatch2D(enc, pipelineDownsample, width: l3Width, height: l3Height) {
            enc.setTexture(l2, index: 0); enc.setTexture(l3, index: 1)
        }
        dispatch2D(enc, pipelineDownsample, width: Self.smallFeatW, height: Self.smallFeatH) {
            enc.setTexture(l2, index: 0); enc.setTexture(small, index: 1)
        }
    }

    private func makeUniforms(
        alpha: Float,
        mode: DKSuperFrameMode,
        flowW: Int,
        flowH: Int,
        searchRadius: Int32,
        hasCoarse: UInt32,
        cutSnapAlpha: Float = 0.5
    ) -> DKSuperFrameUniforms {
        let cutThresh: Float = 0.26
        let lumaJump: Float = 0.28
        return DKSuperFrameUniforms(
            alpha: alpha,
            mode: mode.rawValue,
            flowWidth: UInt32(flowW),
            flowHeight: UInt32(flowH),
            fullWidth: UInt32(targetWidth),
            fullHeight: UInt32(targetHeight),
            cutThreshold: cutThresh,
            lumaJumpThreshold: lumaJump,
            searchRadius: searchRadius,
            hasCoarse: hasCoarse,
            splatWidth: UInt32(l0Width),
            splatHeight: UInt32(l0Height),
            cutSnapAlpha: cutSnapAlpha
        )
    }

    private static func pyramidLongEdge(videoWidth: Int, videoHeight: Int, mode: DKSuperFrameMode) -> Int {
        let is4K = max(videoWidth, videoHeight) > 1920
        switch mode {
        case .off: return 480
        case .fps60, .fps120: return is4K ? 768 : 640
        }
    }

    private static func aspectMatchedSize(videoWidth: Int, videoHeight: Int, maxLongEdge: Int) -> (Int, Int) {
        let longEdge = max(videoWidth, videoHeight)
        let scale = min(1.0, Double(maxLongEdge) / Double(max(1, longEdge)))
        let w = max(64, (Int((Double(videoWidth) * scale).rounded()) / 8) * 8)
        let h = max(48, (Int((Double(videoHeight) * scale).rounded()) / 8) * 8)
        return (w, h)
    }
}
