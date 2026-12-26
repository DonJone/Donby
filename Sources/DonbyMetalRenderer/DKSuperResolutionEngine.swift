import AppKit
import CoreVideo
import Foundation
import Metal
import MetalFX
import ObjectiveC
import simd
import DonbyKernelC

// MARK: - Super Resolution Capability Detection

/// Static hardware capability probes for Apple MetalFX Spatial Scaling and Anime4K Metal compute.
public enum DKSuperResolutionCapability {
    private static let lock = NSLock()
    private static var metalFXCache: [UInt64: Bool] = [:]
    private static var anime4KCache: [UInt64: Bool] = [:]
    private static let minWorkingSetBytes: UInt64 = 512 * 1024 * 1024

    public static func isMetalFXSupported(device: MTLDevice) -> Bool {
        let key = device.registryID
        lock.lock()
        if let cached = metalFXCache[key] { lock.unlock(); return cached }
        lock.unlock()
        let supported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
            && device.recommendedMaxWorkingSetSize >= minWorkingSetBytes
        lock.lock()
        metalFXCache[key] = supported
        lock.unlock()
        return supported
    }

    public static func isDefaultDeviceMetalFXSupported() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return isMetalFXSupported(device: dev)
    }

    public static func isAnime4KSupported(device: MTLDevice) -> Bool {
        let key = device.registryID
        lock.lock()
        if let cached = anime4KCache[key] { lock.unlock(); return cached }
        lock.unlock()
        let supported = device.supportsFamily(.mac2)
            && device.recommendedMaxWorkingSetSize >= minWorkingSetBytes
        lock.lock()
        anime4KCache[key] = supported
        lock.unlock()
        return supported
    }

    public static func isDefaultDeviceAnime4KSupported() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return isAnime4KSupported(device: dev)
    }
}

// MARK: - Telemetry Components & Per-View Associated State

internal struct DKSuperResolutionTelemetryComponents {
    var requestedMode: DKSuperResolutionMode
    var anime4KPreset: DKAnime4KPreset
    var actuallyActive: Bool
    var bypassReason: DKSuperResolutionBypassReason?
    var outputWidth: Int
    var outputHeight: Int
    var lastGpuMs: Double
    var textureBytes: Int

    static let `default` = DKSuperResolutionTelemetryComponents(
        requestedMode: .off, anime4KPreset: .modeA, actuallyActive: false,
        bypassReason: .off, outputWidth: 0, outputHeight: 0, lastGpuMs: 0, textureBytes: 0
    )
}

/// Lock-guarded Super Resolution config/telemetry container plus render-thread GPU resource owner,
/// attached to `DKMetalLayerView` via Obj-C associated objects so `DKMetalLayerView.swift` stays untouched.
internal final class DKSuperResolutionLayerState {
    private let lock = NSLock()
    private var _requestedMode: DKSuperResolutionMode = .off
    private var _anime4KPreset: DKAnime4KPreset = .modeA
    private var _pendingTeardown: Bool = false

    private var _actuallyActive: Bool = false
    private var _bypassReason: DKSuperResolutionBypassReason? = .off
    private var _outputWidth: Int = 0
    private var _outputHeight: Int = 0
    private var _lastGpuMs: Double = 0
    private var _textureBytes: Int = 0

    // Render-thread only (serialized by `DKMetalLayerView.renderLock`).
    private var stagingTexture: MTLTexture?
    private var stagingDeviceRegistryID: UInt64 = 0
    private var metalFXUpscaler: DKMetalFXUpscaler?
    private var anime4KEngine: DKAnime4KEngine?

    var requestedMode: DKSuperResolutionMode {
        get { lock.lock(); defer { lock.unlock() }; return _requestedMode }
        set {
            lock.lock()
            let changed = (_requestedMode != newValue)
            _requestedMode = newValue
            if newValue == .off {
                _pendingTeardown = true
                _actuallyActive = false; _bypassReason = .off
                _outputWidth = 0; _outputHeight = 0; _lastGpuMs = 0
            } else if changed {
                _pendingTeardown = false
            }
            lock.unlock()
        }
    }

    var anime4KPreset: DKAnime4KPreset {
        get { lock.lock(); defer { lock.unlock() }; return _anime4KPreset }
        set { lock.lock(); _anime4KPreset = newValue; lock.unlock() }
    }

    func configSnapshot() -> (mode: DKSuperResolutionMode, preset: DKAnime4KPreset) {
        lock.lock(); defer { lock.unlock() }; return (_requestedMode, _anime4KPreset)
    }

    func telemetrySnapshot() -> DKSuperResolutionTelemetryComponents {
        lock.lock(); defer { lock.unlock() }
        return DKSuperResolutionTelemetryComponents(
            requestedMode: _requestedMode, anime4KPreset: _anime4KPreset,
            actuallyActive: _actuallyActive, bypassReason: _bypassReason,
            outputWidth: _outputWidth, outputHeight: _outputHeight,
            lastGpuMs: _lastGpuMs, textureBytes: _textureBytes
        )
    }

    func recordCompletedGpuMs(_ ms: Double) {
        lock.lock()
        if _actuallyActive { _lastGpuMs = ms }
        lock.unlock()
    }

    func recordResult(active: Bool, bypassReason: DKSuperResolutionBypassReason?, outputWidth: Int, outputHeight: Int) {
        let bytes = currentAllocatedTextureBytes()
        lock.lock()
        _actuallyActive = active
        _bypassReason = bypassReason
        _outputWidth = active ? outputWidth : 0
        _outputHeight = active ? outputHeight : 0
        if !active { _lastGpuMs = 0 }
        _textureBytes = bytes
        lock.unlock()
    }

    func consumePendingTeardownIfNeeded() {
        lock.lock()
        let shouldTeardown = _pendingTeardown
        _pendingTeardown = false
        lock.unlock()
        if shouldTeardown { teardown() }
    }

    /// Releases all GPU staging textures, MetalFX scalers, and Anime4K targets (`textureBytes == 0`).
    func teardown() {
        stagingTexture = nil; stagingDeviceRegistryID = 0
        metalFXUpscaler?.teardown(); metalFXUpscaler = nil
        anime4KEngine?.teardown(); anime4KEngine = nil
        lock.lock()
        _pendingTeardown = false; _actuallyActive = false
        _bypassReason = (_requestedMode == .off) ? .off : _bypassReason
        _outputWidth = 0; _outputHeight = 0; _lastGpuMs = 0; _textureBytes = 0
        lock.unlock()
    }

    /// Pre-staging gate so bypassed / `.off` frames skip staging allocation and Stage-1 pass completely.
    func preflightGate(
        pixelFormat: MTLPixelFormat, device: MTLDevice?,
        sourceWidth: Int, sourceHeight: Int, targetVideoWidth: Int, targetVideoHeight: Int
    ) -> (mode: DKSuperResolutionMode, preset: DKAnime4KPreset, bypassReason: DKSuperResolutionBypassReason?) {
        consumePendingTeardownIfNeeded()
        let cfg = configSnapshot()
        guard cfg.mode != .off else { return (cfg.mode, cfg.preset, .off) }
        guard pixelFormat == .rgba16Float else { return (cfg.mode, cfg.preset, .pixelFormatNotEDR) }
        guard let dev = device else { return (cfg.mode, cfg.preset, .deviceUnsupported) }

        switch cfg.mode {
        case .off:
            return (cfg.mode, cfg.preset, .off)
        case .metalFX:
            guard DKSuperResolutionCapability.isMetalFXSupported(device: dev) else { return (cfg.mode, cfg.preset, .deviceUnsupported) }
            guard DKMetalFXUpscaler.computeTargetSize(
                sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                targetVideoWidth: targetVideoWidth, targetVideoHeight: targetVideoHeight
            ) != nil else { return (cfg.mode, cfg.preset, .sourceAlreadyAtTarget) }
            return (cfg.mode, cfg.preset, nil)
        case .anime4K:
            guard DKSuperResolutionCapability.isAnime4KSupported(device: dev) else { return (cfg.mode, cfg.preset, .deviceUnsupported) }
            if case .bypass(let reason) = DKAnime4KEngine.executionPlan(
                sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                targetVideoWidth: targetVideoWidth, targetVideoHeight: targetVideoHeight,
                preset: cfg.preset
            ) { return (cfg.mode, cfg.preset, reason) }
            return (cfg.mode, cfg.preset, nil)
        }
    }

    func ensureStagingTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        if let existing = stagingTexture, stagingDeviceRegistryID == device.registryID,
           existing.width == width, existing.height == height {
            return existing
        }
        stagingTexture = nil; stagingDeviceRegistryID = 0
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        stagingTexture = tex; stagingDeviceRegistryID = device.registryID
        return tex
    }

    func releaseStagingTexture() {
        stagingTexture = nil; stagingDeviceRegistryID = 0
    }

    func encodeOnLinearTexture(
        commandBuffer: MTLCommandBuffer, inputTexture: MTLTexture,
        targetVideoWidth: Int, targetVideoHeight: Int,
        device: MTLDevice, mode: DKSuperResolutionMode, preset: DKAnime4KPreset
    ) -> DKSuperResolutionEncodeOutcome {
        let regID = device.registryID
        if metalFXUpscaler?.deviceRegistryID != regID { metalFXUpscaler?.teardown(); metalFXUpscaler = nil }
        if anime4KEngine?.deviceRegistryID != regID { anime4KEngine?.teardown(); anime4KEngine = nil }

        let outcome: DKSuperResolutionEncodeOutcome
        switch mode {
        case .off:
            outcome = .bypassed(.off)
        case .metalFX:
            if anime4KEngine != nil { anime4KEngine?.teardown(); anime4KEngine = nil }
            let upscaler: DKMetalFXUpscaler
            if let existing = metalFXUpscaler {
                upscaler = existing
            } else {
                let created = DKMetalFXUpscaler(device: device)
                metalFXUpscaler = created
                upscaler = created
            }
            outcome = upscaler.encode(
                commandBuffer: commandBuffer, inputTexture: inputTexture,
                targetVideoWidth: targetVideoWidth, targetVideoHeight: targetVideoHeight,
                onGpuTimeMs: { [weak self] ms in self?.recordCompletedGpuMs(ms) }
            )
        case .anime4K:
            if metalFXUpscaler != nil { metalFXUpscaler?.teardown(); metalFXUpscaler = nil }
            let engine: DKAnime4KEngine
            if let existing = anime4KEngine {
                engine = existing
            } else if let created = DKAnime4KEngine(device: device) {
                anime4KEngine = created
                engine = created
            } else {
                recordResult(active: false, bypassReason: .allocationFailed, outputWidth: 0, outputHeight: 0)
                return .bypassed(.allocationFailed)
            }
            outcome = engine.encode(
                commandBuffer: commandBuffer, inputTexture: inputTexture,
                targetVideoWidth: targetVideoWidth, targetVideoHeight: targetVideoHeight,
                preset: preset,
                onGpuTimeMs: { [weak self] ms in self?.recordCompletedGpuMs(ms) }
            )
        }

        switch outcome {
        case .upscaled(_, let outW, let outH):
            recordResult(active: true, bypassReason: nil, outputWidth: outW, outputHeight: outH)
        case .bypassed(let reason):
            recordResult(active: false, bypassReason: reason, outputWidth: 0, outputHeight: 0)
        }
        return outcome
    }

    private func currentAllocatedTextureBytes() -> Int {
        var total = 0
        if let st = stagingTexture { total += st.width * st.height * 8 }
        if let fx = metalFXUpscaler { total += fx.allocatedTextureBytes }
        if let a4k = anime4KEngine { total += a4k.allocatedTextureBytes }
        return total
    }
}

// MARK: - DKMetalLayerView Super Resolution Bridge & Render Helpers

private let dkSuperResolutionAssocLock = NSLock()
private var dkSuperResolutionStateKey: UInt8 = 0

extension DKMetalLayerView {
    internal var superResolutionState: DKSuperResolutionLayerState {
        if let existing = objc_getAssociatedObject(self, &dkSuperResolutionStateKey) as? DKSuperResolutionLayerState {
            return existing
        }
        dkSuperResolutionAssocLock.lock()
        defer { dkSuperResolutionAssocLock.unlock() }
        if let existing = objc_getAssociatedObject(self, &dkSuperResolutionStateKey) as? DKSuperResolutionLayerState {
            return existing
        }
        let state = DKSuperResolutionLayerState()
        objc_setAssociatedObject(self, &dkSuperResolutionStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    public var superResolutionMode: DKSuperResolutionMode {
        get { superResolutionState.requestedMode }
        set {
            guard superResolutionState.requestedMode != newValue else { return }
            superResolutionState.requestedMode = newValue
            requestRedraw()
        }
    }

    public var anime4KPreset: DKAnime4KPreset {
        get { superResolutionState.anime4KPreset }
        set {
            guard superResolutionState.anime4KPreset != newValue else { return }
            superResolutionState.anime4KPreset = newValue
            if superResolutionState.requestedMode == .anime4K { requestRedraw() }
        }
    }

    public func setSuperResolutionMode(_ mode: DKSuperResolutionMode) { self.superResolutionMode = mode }
    public func setAnime4KPreset(_ preset: DKAnime4KPreset) { self.anime4KPreset = preset }

    /// Computes exact fitted video rectangle pixel dimensions inside the Metal drawable.
    internal func computeFittedVideoPixelSize(scale: SIMD2<Float>, drawableWidth: Int, drawableHeight: Int) -> (width: Int, height: Int) {
        (max(1, Int((Double(drawableWidth) * Double(scale.x)).rounded())),
         max(1, Int((Double(drawableHeight) * Double(scale.y)).rounded())))
    }

    /// Composes Super Resolution on top of an already-linear Display P3 `.rgba16Float` surface
    /// (invoked from `encodeLinearP3PresentPass` when presenting Super Frame output).
    internal func applySuperResolutionOnLinearTexture(
        commandBuffer: MTLCommandBuffer, sourceTex: MTLTexture,
        scale: SIMD2<Float>, drawableWidth: Int, drawableHeight: Int
    ) -> MTLTexture {
        let state = superResolutionState
        let target = computeFittedVideoPixelSize(scale: scale, drawableWidth: drawableWidth, drawableHeight: drawableHeight)
        let gate = state.preflightGate(
            pixelFormat: metalLayer.pixelFormat, device: device,
            sourceWidth: sourceTex.width, sourceHeight: sourceTex.height,
            targetVideoWidth: target.width, targetVideoHeight: target.height
        )
        if let reason = gate.bypassReason {
            state.recordResult(active: false, bypassReason: reason, outputWidth: 0, outputHeight: 0)
            return sourceTex
        }
        guard let dev = device else {
            state.recordResult(active: false, bypassReason: .deviceUnsupported, outputWidth: 0, outputHeight: 0)
            return sourceTex
        }
        state.releaseStagingTexture()
        if case .upscaled(let outTex, _, _) = state.encodeOnLinearTexture(
            commandBuffer: commandBuffer, inputTexture: sourceTex,
            targetVideoWidth: target.width, targetVideoHeight: target.height,
            device: dev, mode: gate.mode, preset: gate.preset
        ) {
            return outTex
        }
        return sourceTex
    }

    /// Direct-path bi-planar Super Resolution: Stage-1 linear P3 staging -> MetalFX/Anime4K ->
    /// `encodeLinearP3PresentPass` (Stages 2-4 + live ITM scene stats + subtitles).
    internal func tryPresentWithSuperResolutionBiPlanar(
        commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable, cache: CVMetalTextureCache,
        pipeline: MTLRenderPipelineState, yTex: MTLTexture, uvTex: MTLTexture,
        cleanW: Int, cleanH: Int, uMax: Float, vMax: Float,
        scale: SIMD2<Float>, uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride, frameSeed: UInt32,
        itmDecision: (active: Bool, bypassReason: DKITMBypassReason?),
        usedLuminanceAnalyzer: DKSceneLuminanceAnalyzer?, sceneStatsBuffer: MTLBuffer?,
        pendingSceneLuminance: DKSceneLuminanceTelemetry, usedSuperFrameEngine: DKSuperFrameEngine?,
        requestedMode: DKSuperFrameMode, isNewFrame: Bool, cadenceBypassReason: DKSuperFrameBypassReason?
    ) -> (rendered: Bool, synthesized: Bool)? {
        presentDirectSuperResolution(
            commandBuffer: commandBuffer, drawable: drawable, cache: cache,
            sourceWidth: cleanW, sourceHeight: cleanH, scale: scale, uniforms: &uniforms,
            colorOverride: colorOverride, frameSeed: frameSeed, itmDecision: itmDecision,
            usedLuminanceAnalyzer: usedLuminanceAnalyzer, sceneStatsBuffer: sceneStatsBuffer,
            pendingSceneLuminance: pendingSceneLuminance, usedSuperFrameEngine: usedSuperFrameEngine,
            requestedMode: requestedMode, isNewFrame: isNewFrame, cadenceBypassReason: cadenceBypassReason,
            pathPrefix: "biplanar"
        ) { (stagingTex: MTLTexture, u: inout DKGpuColorUniforms) in
            encodeBiPlanarToTexture(
                commandBuffer: commandBuffer, pipeline: pipeline, targetTex: stagingTex,
                yTex: yTex, uvTex: uvTex, uMax: uMax, vMax: vMax, uniforms: &u, colorOverride: colorOverride
            )
        }
    }

    /// Direct-path BGRA Super Resolution: Stage-1 linear P3 staging -> MetalFX/Anime4K -> `encodeLinearP3PresentPass`.
    internal func tryPresentWithSuperResolutionBGRA(
        commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable, cache: CVMetalTextureCache,
        bgraPipeline: MTLRenderPipelineState, bgraTex: MTLTexture, width: Int, height: Int,
        scale: SIMD2<Float>, uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride, frameSeed: UInt32,
        itmDecision: (active: Bool, bypassReason: DKITMBypassReason?),
        usedSuperFrameEngine: DKSuperFrameEngine?,
        requestedMode: DKSuperFrameMode, isNewFrame: Bool, cadenceBypassReason: DKSuperFrameBypassReason?
    ) -> (rendered: Bool, synthesized: Bool)? {
        presentDirectSuperResolution(
            commandBuffer: commandBuffer, drawable: drawable, cache: cache,
            sourceWidth: width, sourceHeight: height, scale: scale, uniforms: &uniforms,
            colorOverride: colorOverride, frameSeed: frameSeed, itmDecision: itmDecision,
            usedLuminanceAnalyzer: nil, sceneStatsBuffer: nil, pendingSceneLuminance: .neutralFallback,
            usedSuperFrameEngine: usedSuperFrameEngine, requestedMode: requestedMode,
            isNewFrame: isNewFrame, cadenceBypassReason: cadenceBypassReason, pathPrefix: "bgra"
        ) { (stagingTex: MTLTexture, u: inout DKGpuColorUniforms) in
            encodeBGRAToTexture(
                commandBuffer: commandBuffer, bgraPipeline: bgraPipeline, targetTex: stagingTex,
                bgraTex: bgraTex, uniforms: u, colorOverride: colorOverride
            )
        }
    }

    private func presentDirectSuperResolution(
        commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable, cache: CVMetalTextureCache,
        sourceWidth: Int, sourceHeight: Int, scale: SIMD2<Float>, uniforms: inout DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride, frameSeed: UInt32,
        itmDecision: (active: Bool, bypassReason: DKITMBypassReason?),
        usedLuminanceAnalyzer: DKSceneLuminanceAnalyzer?, sceneStatsBuffer: MTLBuffer?,
        pendingSceneLuminance: DKSceneLuminanceTelemetry, usedSuperFrameEngine: DKSuperFrameEngine?,
        requestedMode: DKSuperFrameMode, isNewFrame: Bool, cadenceBypassReason: DKSuperFrameBypassReason?,
        pathPrefix: String,
        encodeStage1: (MTLTexture, inout DKGpuColorUniforms) -> Bool
    ) -> (rendered: Bool, synthesized: Bool)? {
        let state = superResolutionState
        let target = computeFittedVideoPixelSize(scale: scale, drawableWidth: drawable.texture.width, drawableHeight: drawable.texture.height)
        let gate = state.preflightGate(
            pixelFormat: metalLayer.pixelFormat, device: device,
            sourceWidth: sourceWidth, sourceHeight: sourceHeight,
            targetVideoWidth: target.width, targetVideoHeight: target.height
        )
        if let reason = gate.bypassReason {
            state.recordResult(active: false, bypassReason: reason, outputWidth: 0, outputHeight: 0)
            return nil
        }
        guard let dev = device, let linearPipe = pipelineLinearP3,
              let stagingTex = state.ensureStagingTexture(device: dev, width: sourceWidth, height: sourceHeight),
              encodeStage1(stagingTex, &uniforms) else {
            state.recordResult(active: false, bypassReason: .allocationFailed, outputWidth: 0, outputHeight: 0)
            return nil
        }
        guard case .upscaled(let upscaledTex, _, _) = state.encodeOnLinearTexture(
            commandBuffer: commandBuffer, inputTexture: stagingTex,
            targetVideoWidth: target.width, targetVideoHeight: target.height,
            device: dev, mode: gate.mode, preset: gate.preset
        ) else { return nil }

        guard encodeLinearP3PresentPass(
            commandBuffer: commandBuffer, drawable: drawable, linearPipe: linearPipe,
            sourceTex: upscaledTex, scale: scale, uniforms: &uniforms,
            colorOverride: colorOverride, frameSeed: frameSeed,
            sceneStatsBuffer: sceneStatsBuffer, allowSuperResolution: false
        ) else {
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
            recordSuperFrameCounters(
                flowDispatchCount: engine.flowDispatchCount, synthFrameCount: engine.synthFrameCount,
                sourceFrameCount: engine.sourceFrameCount, sceneCutCount: engine.sceneCutCount, hasValidPair: engine.hasValidPair
            )
        }
        recordSuperFrameBypassReason(
            DKSuperFrameBypassDecision.evaluate(
                mode: requestedMode, pixelFormat: metalLayer.pixelFormat, isNewFrame: isNewFrame,
                device: device, engine: superFrameEngine, cadenceBypassReason: cadenceBypassReason
            )
        )
        rifeState.recordDirectFrameTelemetry(requestedMode: requestedMode, device: device)
        recordHistoryTextureBytes(superFrameEngine?.allocatedHistoryBytes ?? 0)
        recordRenderPath(gate.mode == .metalFX ? "\(pathPrefix)+metalfx" : "\(pathPrefix)+anime4k")
        commandBuffer.present(drawable)
        commandBuffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
        return (true, false)
    }
}
