import Metal
import DonbyKernelC

/// Why ITM v2 (SDR-to-HDR hue-preserving dynamic range boost) did not actually execute
/// this frame, mirroring the exact double-boost guard evaluated in
/// `DKToneMapConstants.init` (DKVideoColorOverride.swift). Kept as an explicit,
/// user-visible enum rather than a silent internal bool so a stats HUD can show *why*,
/// not just *whether*.
public enum DKITMBypassReason: String, Sendable, Equatable, CaseIterable {
    /// `colorOverride.dynamicRangeBoost == .off` -- user has not enabled SDR-to-HDR.
    case disabledByUser
    /// Source is already HDR/DoVi (`transfer_fn != 0 || use_dovi_chain != 0`) while the
    /// user's target is `.sdr` -- the strict double-boost guard forces `effectiveBoost = .off`.
    case sourceAlreadyHDR
    /// Profile 5 (IPTPQc2) DoVi path: `dynamicRange == .hdr10 && transfer_fn == 1 &&
    /// use_dovi_chain != 0` locks a static 1000-nit peak; ITM boost is not applicable here.
    case doViActive
}

/// Why Super Frame (MCFI interpolation) did not actually run this tick.
public enum DKSuperFrameBypassReason: String, Sendable, Equatable, CaseIterable {
    /// `DKSuperFrameMode == .off` (not enabled).
    case off
    /// `metalLayer.pixelFormat != .rgba16Float` -- SuperFrame is hard-gated to the EDR
    /// pipeline; silently inert on the SDR/low-power `.bgra8Unorm_srgb` fallback path.
    case pixelFormatNotEDR
    /// `DKSuperFrameCapability.isSupported(device:)` returned false (sub-family-2 GPU or
    /// < 512MB recommended working set).
    case deviceUnsupported
    /// This tick re-presented a buffer the renderer already has (`isNewFrame == false`,
    /// e.g. a dedup/redraw tick) rather than a genuinely new decoded frame.
    case notThisTick
    /// Engine exists but has not yet ingested 2 consecutive real frames
    /// (`hasValidPair == false`) -- still building history after a reset/seek/source switch.
    case buildingHistory
    /// The active render path never dispatches `superFrameEngine` at all regardless of mode.
    case renderPathUnsupported
    /// Playback is currently paused or seeking.
    case paused
    /// Playback rate is outside the supported `[0.5x, 2.0x]` interpolation window.
    case rateOutOfRange
    /// Effective source frame rate already approaches or exceeds display refresh rate
    /// (e.g. 60fps source on a 60Hz display) -- auto-bypassed to save GPU power.
    case highSourceFPS
    /// Still observing initial source frame intervals before locking cadence.
    case lockingCadence
}

/// Why Super Resolution (MetalFX / Anime4K) did not actually execute this frame.
public enum DKSuperResolutionBypassReason: String, Sendable, Equatable, CaseIterable {
    case off
    case pixelFormatNotEDR
    case deviceUnsupported
    case sourceAlreadyAtTarget
    case allocationFailed
}

/// Honest state of the scene-adaptive luminance key feeding ITM v2, as actually bound by
/// the renderer for THIS frame's fragment pass -- never a config echo.
public enum DKSceneLuminanceTelemetry: Sendable, Equatable {
    /// Real GPU-computed EMA log-average/peak, successfully read back to the CPU via the
    /// throttled (2-4Hz) HUD readback path. `dispatchCount` is the analyzer's lifetime
    /// dispatch count (not a per-tick value), for corroborating that readback is current.
    case live(logAvg: Float, peak: Float, dispatchCount: UInt64)
    /// The live analyzer path IS bound and driving this frame's tone-mapping, but no CPU
    /// readback has completed yet (telemetry just enabled, or still in flight) -- never
    /// fabricate a key/peak here.
    case livePendingReadback(dispatchCount: UInt64)
    /// A bare/neutral `DKSceneLuminanceStats()` (key 0.18 / peak 1.0) is bound instead of the
    /// live analyzer -- `renderInterpolatedFrame`, `renderBGRA`, or the main pass when the
    /// adaptive-key gate (`dynamicRangeBoost != .off && transfer_fn == 0 &&
    /// use_dovi_chain == 0 && edr_headroom > 1.05`) is false.
    case neutralFallback
    /// No scene-luminance stats buffer is relevant this frame (reserved for paths with no
    /// stats buffer bound at all; not currently reached by any render path).
    case notApplicable
}

/// Zero-fabrication runtime telemetry for SDR-to-HDR (ITM v2) and Super Frame (MCFI),
/// pulled from state the renderer already captured at its real per-frame decision points --
/// never recomputed or guessed at snapshot time. "Requested" fields are honest config
/// passthrough (what the user asked for); "Actually executed/active" fields and bypass
/// reasons are the real runtime gate result -- the two are never conflated.
///
/// Reading this snapshot (`Coordinator.telemetrySnapshot()` / `DKMetalTelemetryBridge.snapshot()`)
/// is lock-guarded struct reads only, no GPU work -- safe to poll at 2-4Hz from SwiftUI even
/// while playback is live.
public struct DKRenderTelemetrySnapshot: Sendable, Equatable {
    public var gpuName: String
    public var sourceWidth: Int
    public var sourceHeight: Int
    public var metalPixelFormat: String
    public var displayRefreshHz: Double
    /// Source cadence, from `DKSuperFrameCadence.estimatedSourceDuration` once locked
    /// (PTS-delta median over 6-12 samples). 0 until locked -- never a container/stream-declared rate.
    public var decodedSourceFPS: Double
    /// EMA of actual `nextDrawable()`-presented frame intervals (real frames only).
    public var presentedTotalFPS: Double
    /// EMA of actual `renderInterpolatedFrame(alpha:)` success intervals (synthetic ticks only).
    public var interpolatedFPS: Double
    public var itmRequestedStrength: Float
    public var itmActuallyExecuted: Bool
    public var itmBypassReason: DKITMBypassReason?
    public var itmExecutedFrames: UInt64
    public var superFrameRequestedMode: DKSuperFrameMode
    public var superFrameActuallyActive: Bool
    public var superFrameBypassReason: DKSuperFrameBypassReason?
    public var superFrameRequestedEngine: DKSuperFrameEngineKind
    public var superFrameActiveEngine: DKSuperFrameEngineKind?
    public var rifeModelCompiled: Bool
    public var rifeLastInferenceMs: Double
    public var rifeFallbackReason: String?
    public var superResolutionRequestedMode: DKSuperResolutionMode
    public var superResolutionAnime4KPreset: DKAnime4KPreset
    public var superResolutionActuallyActive: Bool
    public var superResolutionBypassReason: DKSuperResolutionBypassReason?
    public var superResolutionOutputWidth: Int
    public var superResolutionOutputHeight: Int
    public var superResolutionLastGpuMs: Double
    public var superResolutionTextureBytes: Int
    public var flowDispatchCount: UInt64
    public var synthFrameCount: UInt64
    public var sourceFrameCount: UInt64
    public var sceneCutCount: UInt64
    /// Total content-level duplicate source frames skipped by cross-frame interpolation.
    public var duplicateSkippedCount: UInt64
    /// The alpha most recently passed into `renderInterpolatedFrame`, or nil if none yet.
    public var lastAlpha: Float?
    public var hasValidPair: Bool
    /// Sum of all currently-allocated Super Frame history/flow/synth texture bytes (0 while
    /// the engine has no targets allocated, e.g. SuperFrame off or torn down).
    public var historyTextureBytes: Int
    public var renderPath: String
    public var dedupSkipCount: Int
    public var maxTickGapMs: Double
    public var acqNilCount: Int
    public var ticksSinceRender: Int
    public var renderFalseCount: Int
    public var sceneLuminance: DKSceneLuminanceTelemetry
    public var wantsEDR: Bool
    /// `NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue`-derived headroom,
    /// cached per screen-change notification -- not a static config constant.
    public var edrHeadroom: Float

    public static let empty = DKRenderTelemetrySnapshot(
        gpuName: "\u{2014}",
        sourceWidth: 0,
        sourceHeight: 0,
        metalPixelFormat: "\u{2014}",
        displayRefreshHz: 60,
        decodedSourceFPS: 0,
        presentedTotalFPS: 0,
        interpolatedFPS: 0,
        itmRequestedStrength: 0,
        itmActuallyExecuted: false,
        itmBypassReason: .disabledByUser,
        itmExecutedFrames: 0,
        superFrameRequestedMode: .off,
        superFrameActuallyActive: false,
        superFrameBypassReason: .off,
        superFrameRequestedEngine: .opticalFlow,
        superFrameActiveEngine: nil,
        rifeModelCompiled: false,
        rifeLastInferenceMs: 0,
        rifeFallbackReason: nil,
        superResolutionRequestedMode: .off,
        superResolutionAnime4KPreset: .modeA,
        superResolutionActuallyActive: false,
        superResolutionBypassReason: .off,
        superResolutionOutputWidth: 0,
        superResolutionOutputHeight: 0,
        superResolutionLastGpuMs: 0,
        superResolutionTextureBytes: 0,
        flowDispatchCount: 0,
        synthFrameCount: 0,
        sourceFrameCount: 0,
        sceneCutCount: 0,
        duplicateSkippedCount: 0,
        lastAlpha: nil,
        hasValidPair: false,
        historyTextureBytes: 0,
        renderPath: "idle",
        dedupSkipCount: 0,
        maxTickGapMs: 0,
        acqNilCount: 0,
        ticksSinceRender: 0,
        renderFalseCount: 0,
        sceneLuminance: .notApplicable,
        wantsEDR: false,
        edrHeadroom: 1.0
    )
}

/// Pure mirror of the real double-boost guard in `DKToneMapConstants.init`, factored out so
/// `DKMetalLayerView+Rendering.swift` can record telemetry with one call at each real
/// decision point instead of duplicating/growing past its line budget.
enum DKITMDecision {
    static func evaluate(uniforms: DKGpuColorUniforms, colorOverride: DKVideoColorOverride) -> (active: Bool, bypassReason: DKITMBypassReason?) {
        guard colorOverride.dynamicRangeBoost != .off else {
            return (false, .disabledByUser)
        }
        let sourceAlreadyHDR = (uniforms.transfer_fn != 0 || uniforms.use_dovi_chain != 0)
        if sourceAlreadyHDR && colorOverride.dynamicRange == .sdr {
            return (false, .sourceAlreadyHDR)
        }
        if colorOverride.dynamicRange == .hdr10 && uniforms.transfer_fn == 1 && uniforms.use_dovi_chain != 0 {
            return (false, .doViActive)
        }
        return (true, nil)
    }
}

/// Pure mirror of the real Super Frame activation gate combining cadence and GPU gates.
enum DKSuperFrameBypassDecision {
    static func evaluate(
        mode: DKSuperFrameMode,
        pixelFormat: MTLPixelFormat,
        isNewFrame: Bool,
        device: MTLDevice?,
        engine: DKSuperFrameEngine?,
        cadenceBypassReason: DKSuperFrameBypassReason? = nil
    ) -> DKSuperFrameBypassReason? {
        guard mode != .off else { return .off }
        guard pixelFormat == .rgba16Float else { return .pixelFormatNotEDR }
        guard let device, DKSuperFrameCapability.isSupported(device: device) else { return .deviceUnsupported }
        if let cadenceBypassReason { return cadenceBypassReason }
        guard let engine, engine.hasValidPair else { return .buildingHistory }
        if !isNewFrame && engine.synthFrameCount == 0 { return .notThisTick }
        return nil
    }
}

extension DKRenderTelemetrySnapshot {
    /// Assembles a snapshot from lock-guarded values the Coordinator and view already
    /// captured at their real decision points, kept out of `DKMetalVideoView.swift` /
    /// `DKMetalLayerView.swift` to stay within their line budgets.
    static func build(
        decodedSourceFPS: Double,
        presentedTotalFPS: Double,
        interpolatedFPS: Double,
        lastAlpha: Float?,
        superFrameRequestedMode: DKSuperFrameMode,
        duplicateSkippedCount: UInt64 = 0,
        ticksSinceRender: Int,
        maxTickGapMs: Double,
        dedupSkipCount: Int,
        renderFalseCount: Int,
        acqNilCount: Int,
        display: DKMetalLayerView.DisplayTelemetry,
        components: DKMetalLayerView.RenderTelemetryComponents,
        rife: DKRIFETelemetryComponents = DKRIFETelemetryComponents(requestedEngine: .opticalFlow, activeEngine: nil, modelCompiled: false, lastInferenceMs: 0, fallbackReason: nil),
        superResolution: DKSuperResolutionTelemetryComponents = .default
    ) -> DKRenderTelemetrySnapshot {
        var superFrameBypassReason = components.superFrameBypassReason
        if superFrameRequestedMode == .off { superFrameBypassReason = .off }
        let isActuallyActive = components.superFrameActuallyActive && superFrameRequestedMode != .off
        let activeEngine: DKSuperFrameEngineKind? = isActuallyActive ? (rife.activeEngine ?? .opticalFlow) : nil
        let fallbackReason: String? = (superFrameRequestedMode == .off || rife.requestedEngine == .opticalFlow) ? nil : rife.fallbackReason
        let srActive = superResolution.actuallyActive && superResolution.requestedMode != .off
        let srBypass: DKSuperResolutionBypassReason? = (superResolution.requestedMode == .off) ? .off : superResolution.bypassReason
        return DKRenderTelemetrySnapshot(
            gpuName: display.gpuName,
            sourceWidth: display.sourceWidth,
            sourceHeight: display.sourceHeight,
            metalPixelFormat: display.pixelFormat,
            displayRefreshHz: display.displayRefreshHz,
            decodedSourceFPS: decodedSourceFPS,
            presentedTotalFPS: presentedTotalFPS,
            interpolatedFPS: interpolatedFPS,
            itmRequestedStrength: display.itmRequestedStrength,
            itmActuallyExecuted: components.itmActive,
            itmBypassReason: components.itmBypassReason,
            itmExecutedFrames: components.itmExecutedFrames,
            superFrameRequestedMode: superFrameRequestedMode,
            superFrameActuallyActive: isActuallyActive,
            superFrameBypassReason: superFrameBypassReason,
            superFrameRequestedEngine: rife.requestedEngine,
            superFrameActiveEngine: activeEngine,
            rifeModelCompiled: rife.modelCompiled,
            rifeLastInferenceMs: rife.lastInferenceMs,
            rifeFallbackReason: fallbackReason,
            superResolutionRequestedMode: superResolution.requestedMode,
            superResolutionAnime4KPreset: superResolution.anime4KPreset,
            superResolutionActuallyActive: srActive,
            superResolutionBypassReason: srBypass,
            superResolutionOutputWidth: srActive ? superResolution.outputWidth : 0,
            superResolutionOutputHeight: srActive ? superResolution.outputHeight : 0,
            superResolutionLastGpuMs: srActive ? superResolution.lastGpuMs : 0,
            superResolutionTextureBytes: superResolution.textureBytes,
            flowDispatchCount: components.flowDispatchCount,
            synthFrameCount: components.synthFrameCount,
            sourceFrameCount: components.sourceFrameCount,
            sceneCutCount: components.sceneCutCount,
            duplicateSkippedCount: duplicateSkippedCount,
            lastAlpha: lastAlpha,
            hasValidPair: components.hasValidPair,
            historyTextureBytes: components.historyTextureBytes,
            renderPath: components.renderPath,
            dedupSkipCount: dedupSkipCount,
            maxTickGapMs: maxTickGapMs,
            acqNilCount: acqNilCount,
            ticksSinceRender: ticksSinceRender,
            renderFalseCount: renderFalseCount,
            sceneLuminance: components.sceneLuminance,
            wantsEDR: display.wantsEDR,
            edrHeadroom: display.edrHeadroom
        )
    }
}

extension DKMetalLayerView {
    /// Config-passthrough display facts pulled live at snapshot time (not recorded per-frame
    /// -- these are either already-cached view state or honest "requested" config, never a
    /// runtime-gate result).
    struct DisplayTelemetry {
        var gpuName: String
        var sourceWidth: Int
        var sourceHeight: Int
        var pixelFormat: String
        var displayRefreshHz: Double
        var wantsEDR: Bool
        var itmRequestedStrength: Float
        var edrHeadroom: Float
    }

    func currentDisplayTelemetry(displayRefreshHz: Double) -> DisplayTelemetry {
        let pb = lastPixelBuffer
        let width = pb.map { CVPixelBufferGetWidth($0) } ?? 0
        let height = pb.map { CVPixelBufferGetHeight($0) } ?? 0
        let pf: String
        switch metalLayer.pixelFormat {
        case .rgba16Float: pf = "rgba16Float"
        case .bgra8Unorm_srgb: pf = "bgra8Unorm_srgb"
        default: pf = "fmt(\(metalLayer.pixelFormat.rawValue))"
        }
        let strength: Float
        switch colorOverride.dynamicRangeBoost {
        case .off: strength = 0.0
        case .low: strength = 0.33
        case .medium: strength = 0.66
        case .high: strength = 1.0
        }
        return DisplayTelemetry(
            gpuName: device?.name ?? "\u{2014}",
            sourceWidth: width,
            sourceHeight: height,
            pixelFormat: pf,
            displayRefreshHz: displayRefreshHz,
            wantsEDR: metalLayer.wantsExtendedDynamicRangeContent,
            itmRequestedStrength: strength,
            edrHeadroom: currentEDRHeadroom
        )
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

        // Match native Retina / 4K physical drawable pixels (up to 3840px long edge) for 1:1 crisp typography
        // without bilinear upscaling blur on MacBook Pro Retina (3024-3456px) or 4K displays.
        let maxEdge: CGFloat = 3840.0
        let canvasW: Int32
        let canvasH: Int32
        if viewW <= maxEdge && viewH <= maxEdge && viewW >= 360.0 && viewH >= 360.0 {
            canvasW = Int32(viewW.rounded())
            canvasH = Int32(viewH.rounded())
        } else if viewAspect >= 1.0 {
            let wFloat = min(maxEdge, max(360.0, viewW))
            let hFloat = max(360.0, (wFloat / viewAspect).rounded())
            canvasW = Int32(wFloat.rounded())
            canvasH = Int32(hFloat.rounded())
        } else {
            let hFloat = min(maxEdge, max(360.0, viewH))
            let wFloat = max(360.0, (hFloat * viewAspect).rounded())
            canvasW = Int32(wFloat.rounded())
            canvasH = Int32(hFloat.rounded())
        }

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
}

/// Thin, SwiftUI-owned handle that lets the HUD overlay toggle telemetry collection on/off
/// (zero GPU-readback cost while off) and pull a snapshot, without the overlay needing any
/// reference to the AppKit/Metal view or its Coordinator directly.
public final class DKMetalTelemetryBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var _isTelemetryEnabled: Bool = false
    private weak var coordinator: DKMetalVideoView.Coordinator?

    public init() {}

    public var isTelemetryEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isTelemetryEnabled
        }
        set {
            lock.lock()
            _isTelemetryEnabled = newValue
            let target = coordinator
            lock.unlock()
            target?.setTelemetryReadbackEnabled(newValue)
        }
    }

    func attach(coordinator: DKMetalVideoView.Coordinator) {
        lock.lock()
        self.coordinator = coordinator
        let enabled = _isTelemetryEnabled
        lock.unlock()
        coordinator.setTelemetryReadbackEnabled(enabled)
    }

    public func snapshot() -> DKRenderTelemetrySnapshot {
        lock.lock()
        let c = coordinator
        lock.unlock()
        return c?.telemetrySnapshot() ?? .empty
    }
}
