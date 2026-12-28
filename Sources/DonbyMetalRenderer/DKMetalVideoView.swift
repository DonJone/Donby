import SwiftUI
import AppKit
import CoreVideo
import DonbyKernelC

// MARK: - Paused Subtitle Redraw Trigger

public final class MetalSubtitleRedrawTrigger: @unchecked Sendable {
    private let lock = NSLock()
    private var _generation: UInt64 = 0
    private weak var layerView: DKMetalLayerView?

    public init() {}

    public func requestPausedRedraw() {
        lock.lock()
        _generation &+= 1
        let target = layerView
        lock.unlock()
        target?.requestRedraw()
    }

    fileprivate func attach(to view: DKMetalLayerView?) {
        lock.lock()
        layerView = view
        lock.unlock()
    }

    fileprivate var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }
}

// MARK: - SwiftUI Representable

public struct DKMetalVideoView: NSViewRepresentable {
    public let playerHandle: OpaquePointer?
    public let controlsOcclusionHeight: CGFloat
    public let subtitleHDRPeakNits: Float
    public let antiOcclusionEnabled: Bool
    public let subtitleStyleRevision: Int
    public let subtitleRedrawTrigger: MetalSubtitleRedrawTrigger?
    public let colorOverride: DKVideoColorOverride
    public let superFrameMode: DKSuperFrameMode
    public var superFrameEngine: DKSuperFrameEngineKind = .opticalFlow
    public var rifeModelURL: URL? = nil
    public var superResolutionMode: DKSuperResolutionMode = .off
    public var anime4KPreset: DKAnime4KPreset = .modeA
    public let onFirstFrameRendered: (() -> Void)?
    public let onRenderDiagnostic: ((String) -> Void)?
    public let telemetryBridge: DKMetalTelemetryBridge?

    public init(
        playerHandle: OpaquePointer?,
        controlsOcclusionHeight: CGFloat = 0,
        subtitleHDRPeakNits: Float = 203.0,
        antiOcclusionEnabled: Bool = false,
        subtitleStyleRevision: Int = 0,
        subtitleRedrawTrigger: MetalSubtitleRedrawTrigger? = nil,
        colorOverride: DKVideoColorOverride = .default,
        superFrameMode: DKSuperFrameMode = .off,
        superFrameEngine: DKSuperFrameEngineKind = .opticalFlow,
        rifeModelURL: URL? = nil,
        superResolutionMode: DKSuperResolutionMode = .off,
        anime4KPreset: DKAnime4KPreset = .modeA,
        onFirstFrameRendered: (() -> Void)? = nil,
        onRenderDiagnostic: ((String) -> Void)? = nil,
        telemetryBridge: DKMetalTelemetryBridge? = nil
    ) {
        self.playerHandle = playerHandle
        self.controlsOcclusionHeight = controlsOcclusionHeight
        self.subtitleHDRPeakNits = subtitleHDRPeakNits
        self.antiOcclusionEnabled = antiOcclusionEnabled
        self.subtitleStyleRevision = subtitleStyleRevision
        self.subtitleRedrawTrigger = subtitleRedrawTrigger
        self.colorOverride = colorOverride
        self.superFrameMode = superFrameMode
        self.superFrameEngine = superFrameEngine
        self.rifeModelURL = rifeModelURL
        self.superResolutionMode = superResolutionMode
        self.anime4KPreset = anime4KPreset
        self.onFirstFrameRendered = onFirstFrameRendered
        self.onRenderDiagnostic = onRenderDiagnostic
        self.telemetryBridge = telemetryBridge
    }

    public func makeNSView(context: Context) -> DKMetalLayerView {
        let view = DKMetalLayerView()
        view.controlsOcclusionHeightPoints = controlsOcclusionHeight
        view.subtitleHDRPeakNits = subtitleHDRPeakNits
        view.antiOcclusionEnabled = antiOcclusionEnabled
        view.colorOverride = colorOverride
        view.setSuperFrameMode(superFrameMode)
        view.setSuperFrameEngine(superFrameEngine)
        view.setRIFEModelURL(rifeModelURL)
        view.setSuperResolutionMode(superResolutionMode)
        view.setAnime4KPreset(anime4KPreset)
        let coordinator = context.coordinator
        coordinator.superFrameMode = superFrameMode
        coordinator.updateDisplay(screen: view.window?.screen ?? NSScreen.main)
        coordinator.lastSubtitleStyleRevision = subtitleStyleRevision
        coordinator.lastSubtitleRedrawTriggerGen = subtitleRedrawTrigger?.generation ?? 0
        coordinator.onFirstFrameRendered = onFirstFrameRendered
        coordinator.onRenderDiagnostic = onRenderDiagnostic
        subtitleRedrawTrigger?.attach(to: view)
        view.onDetachFromWindow = { [weak coordinator] in
            coordinator?.stopDisplayLink()
        }
        telemetryBridge?.attach(coordinator: coordinator)
        context.coordinator.startDisplayLink(for: view, player: playerHandle)
        return view
    }

    public func updateNSView(_ nsView: DKMetalLayerView, context: Context) {
        nsView.controlsOcclusionHeightPoints = controlsOcclusionHeight
        nsView.subtitleHDRPeakNits = subtitleHDRPeakNits
        nsView.antiOcclusionEnabled = antiOcclusionEnabled
        if nsView.colorOverride != colorOverride {
            nsView.colorOverride = colorOverride
        }
        if nsView.superFrameMode != superFrameMode {
            nsView.setSuperFrameMode(superFrameMode)
        }
        if nsView.superFrameEngineKind != superFrameEngine {
            nsView.setSuperFrameEngine(superFrameEngine)
        }
        if nsView.rifeModelURL != rifeModelURL {
            nsView.setRIFEModelURL(rifeModelURL)
        }
        if nsView.superResolutionMode != superResolutionMode { nsView.setSuperResolutionMode(superResolutionMode) }
        if nsView.anime4KPreset != anime4KPreset { nsView.setAnime4KPreset(anime4KPreset) }
        context.coordinator.superFrameMode = superFrameMode
        context.coordinator.updateDisplay(screen: nsView.window?.screen ?? NSScreen.main)
        context.coordinator.onFirstFrameRendered = onFirstFrameRendered
        context.coordinator.onRenderDiagnostic = onRenderDiagnostic
        subtitleRedrawTrigger?.attach(to: nsView)
        if context.coordinator.lastSubtitleStyleRevision != subtitleStyleRevision {
            context.coordinator.lastSubtitleStyleRevision = subtitleStyleRevision
            nsView.requestRedraw()
        }
        if let trigger = subtitleRedrawTrigger,
           context.coordinator.lastSubtitleRedrawTriggerGen != trigger.generation {
            context.coordinator.lastSubtitleRedrawTriggerGen = trigger.generation
            nsView.requestRedraw()
        }
        telemetryBridge?.attach(coordinator: context.coordinator)
        if context.coordinator.player != playerHandle {
            context.coordinator.updatePlayer(playerHandle)
        }
    }

    public static func dismantleNSView(_ nsView: DKMetalLayerView, coordinator: Coordinator) {
        coordinator.stopDisplayLink()
        nsView.releasePlaybackResourcesOnExit()
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: DKMetalLayerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public final class Coordinator {
        private let playerLock = NSLock()
        private let tickGate = NSLock()
        private var _player: OpaquePointer?
        public var player: OpaquePointer? {
            get {
                playerLock.lock()
                defer { playerLock.unlock() }
                return _player
            }
            set {
                updatePlayer(newValue)
            }
        }
        private weak var view: DKMetalLayerView?
        private let driver = DKDisplayLinkDriver()
        fileprivate var lastSubtitleStyleRevision: Int = 0
        fileprivate var lastSubtitleRedrawTriggerGen: UInt64 = 0
        private var redrawObserver: NSObjectProtocol?
        var lastPts: Double = -1.0
        private var lastSeededPts: Double = -1.0
        private var _superFrameMode: DKSuperFrameMode = .off
        private var _displayRefreshPeriod: Double = 1.0 / 60.0
        private var _displayID: CGDirectDisplayID = 0
        private var superFrameCadence = DKSuperFrameCadence()
        private var duplicateDetector = DKSuperFrameDuplicateDetector()
        private var duplicateDetectorNeedsReset: Bool = false
        private var lastObservedPixbuf: CVPixelBuffer?
        private var duplicateSkippedCount: UInt64 = 0
        private var wasSuperFrameInterpolating: Bool = false
        var superFrameMode: DKSuperFrameMode {
            get { playerLock.lock(); defer { playerLock.unlock() }; return _superFrameMode }
            set {
                playerLock.lock()
                let changed = (_superFrameMode != newValue)
                _superFrameMode = newValue
                if changed {
                    superFrameCadence.reset()
                    duplicateDetectorNeedsReset = true
                    lastObservedPixbuf = nil
                    duplicateSkippedCount = 0
                    interpolatedFPSCounter.reset()
                    lastAlpha = nil
                    wasSuperFrameInterpolating = false
                }
                playerLock.unlock()
            }
        }
        var displayRefreshPeriod: Double {
            get { playerLock.lock(); defer { playerLock.unlock() }; return _displayRefreshPeriod }
            set { playerLock.lock(); _displayRefreshPeriod = max(1.0 / 240.0, min(1.0 / 24.0, newValue)); playerLock.unlock() }
        }
        func updateDisplay(screen: NSScreen?) {
            let target = screen ?? NSScreen.main
            let fps = target?.maximumFramesPerSecond ?? 60
            let did = (target?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            playerLock.lock()
            _displayRefreshPeriod = max(1.0 / 240.0, min(1.0 / 24.0, 1.0 / Double(max(30, fps))))
            _displayID = did
            playerLock.unlock()
            if did != 0 {
                driver.setDisplayID(did)
            }
        }
        var lastBufferPtr: UnsafeMutableRawPointer?
        var lastSubSerial: UInt64 = UInt64.max
        private var lastPausedCheckTime: TimeInterval = 0
        private var didNotifyFirstFrame: Bool = false
        private var firstFrameRenderUptime: TimeInterval = 0
        private var lastPresentedFrameUptime: TimeInterval = 0
        private var lastTickUptime: TimeInterval = 0
        private var ticksSinceRender: Int = 0
        private var dedupSkipCount: Int = 0
        private var renderFalseCount: Int = 0
        private var acqNilCount: Int = 0
        private var maxTickGapMs: Double = 0
        private var sourceFPSCounter = DKSlidingFPSCounter(capacity: 256)
        private var presentedFPSCounter = DKSlidingFPSCounter(capacity: 300)
        private var interpolatedFPSCounter = DKSlidingFPSCounter(capacity: 300)
        private var lastAlpha: Float?
        private var _telemetryReadbackEnabled: Bool = false
        private var _onFirstFrameRendered: (() -> Void)?
        private var _onRenderDiagnostic: ((String) -> Void)?
        private var lastViewportVideoW: Int = 0
        private var lastViewportVideoH: Int = 0
        private var lastViewportDrawableW: CGFloat = 0
        private var lastViewportDrawableH: CGFloat = 0
        private var lastViewportMetrics: (canvasW: Int32, canvasH: Int32, marginT: Int32, marginB: Int32, marginL: Int32, marginR: Int32) = (0, 0, 0, 0, 0, 0)

        public init() {
            redrawObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("DonbyMetalRequestPausedSubtitleRedraw"),
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let requestedHandle = note.userInfo?["handle"] as? UInt else {
                    return
                }
                self.playerLock.lock()
                let p = self._player
                let v = self.view
                self.playerLock.unlock()
                guard let p, let v, requestedHandle == UInt(bitPattern: p) else { return }
                v.requestRedraw()
            }
        }
        /// Driven by `DKMetalTelemetryBridge.isTelemetryEnabled`; forwarded to the view so
        /// `DKSceneLuminanceAnalyzer`'s HUD-readback blit stays off (zero cost) by default.
        func setTelemetryReadbackEnabled(_ enabled: Bool) {
            playerLock.lock()
            _telemetryReadbackEnabled = enabled
            let v = view
            playerLock.unlock()
            v?.telemetryReadbackEnabled = enabled
        }

        /// Zero-fabrication pull: lock-guarded struct reads of counters/state this
        /// Coordinator and its view already captured at their real per-frame decision
        /// points -- no GPU work, safe to call from a 2-4Hz SwiftUI poll.
        public func telemetrySnapshot() -> DKRenderTelemetrySnapshot {
            let now = ProcessInfo.processInfo.systemUptime
            playerLock.lock()
            let estSrcDur = superFrameCadence.estimatedSourceDuration
            let measuredSourceFPS = sourceFPSCounter.rate(now: now)
            let presentedFPS = presentedFPSCounter.rate(now: now)
            let interpolatedFPS = interpolatedFPSCounter.rate(now: now)
            let alpha = lastAlpha
            let sfMode = _superFrameMode
            let dupSkipped = duplicateSkippedCount
            let ticks = ticksSinceRender
            let maxGap = maxTickGapMs
            let dedup = dedupSkipCount
            let renFalse = renderFalseCount
            let acqNil = acqNilCount
            let v = view
            let refreshHz = 1.0 / _displayRefreshPeriod
            playerLock.unlock()
            guard let v else { return .empty }
            let decodedFPS = measuredSourceFPS > 0 ? measuredSourceFPS : (estSrcDur > 0 ? 1.0 / estSrcDur : 0)
            return .build(decodedSourceFPS: decodedFPS, presentedTotalFPS: presentedFPS, interpolatedFPS: interpolatedFPS, lastAlpha: alpha, superFrameRequestedMode: sfMode, duplicateSkippedCount: dupSkipped, ticksSinceRender: ticks, maxTickGapMs: maxGap, dedupSkipCount: dedup, renderFalseCount: renFalse, acqNilCount: acqNil, display: v.currentDisplayTelemetry(displayRefreshHz: refreshHz), components: v.currentRenderTelemetry(), rife: v.rifeState.telemetrySnapshot(), superResolution: v.superResolutionState.telemetrySnapshot())
        }

        public var onRenderDiagnostic: ((String) -> Void)? {
            get {
                playerLock.lock()
                defer { playerLock.unlock() }
                return _onRenderDiagnostic
            }
            set {
                playerLock.lock()
                _onRenderDiagnostic = newValue
                playerLock.unlock()
            }
        }
        public var onFirstFrameRendered: (() -> Void)? {
            get {
                playerLock.lock()
                defer { playerLock.unlock() }
                return _onFirstFrameRendered
            }
            set {
                playerLock.lock()
                _onFirstFrameRendered = newValue
                playerLock.unlock()
            }
        }

        private struct SubtitleSyncState {
            unowned var view: DKMetalLayerView
            var updatedSerial: UInt64
            var changed: Bool = false
        }

        public func startDisplayLink(for view: DKMetalLayerView, player: OpaquePointer?) {
            playerLock.lock()
            self.view = view
            self.lastPts = -1.0
            self.lastSeededPts = -1.0
            self.lastBufferPtr = nil
            self.lastObservedPixbuf = nil
            self.duplicateDetectorNeedsReset = true
            self.duplicateSkippedCount = 0
            self.lastSubSerial = UInt64.max
            self.lastViewportVideoW = 0
            self.lastViewportVideoH = 0
            self.lastViewportDrawableW = 0
            self.lastViewportDrawableH = 0
            self.lastViewportMetrics = (0, 0, 0, 0, 0, 0)
            self._player = player
            self.didNotifyFirstFrame = false
            self.firstFrameRenderUptime = 0
            self.lastPresentedFrameUptime = 0
            self.lastTickUptime = 0
            self.ticksSinceRender = 0
            self.dedupSkipCount = 0
            self.renderFalseCount = 0
            self.acqNilCount = 0
            self.maxTickGapMs = 0
            self.sourceFPSCounter.reset()
            self.presentedFPSCounter.reset()
            self.interpolatedFPSCounter.reset()
            self.lastAlpha = nil
            self.wasSuperFrameInterpolating = false
            let displayID = self._displayID
            playerLock.unlock()

            guard player != nil else {
                view.hasExternalDisplayLink = false
                driver.stop()
                return
            }

            view.hasExternalDisplayLink = true
            driver.start(displayID: displayID) { [weak self] in
                self?.tick()
            }
        }

        public func updatePlayer(_ newPlayer: OpaquePointer?) {
            playerLock.lock()
            let oldPlayer = _player
            _player = newPlayer
            lastPts = -1.0
            lastSeededPts = -1.0
            superFrameCadence.reset()
            duplicateDetectorNeedsReset = true
            lastBufferPtr = nil
            lastObservedPixbuf = nil
            duplicateSkippedCount = 0
            lastSubSerial = UInt64.max
            lastViewportVideoW = 0
            lastViewportVideoH = 0
            lastViewportDrawableW = 0
            lastViewportDrawableH = 0
            lastViewportMetrics = (0, 0, 0, 0, 0, 0)
            didNotifyFirstFrame = false
            firstFrameRenderUptime = 0
            lastPresentedFrameUptime = 0
            lastTickUptime = 0
            ticksSinceRender = 0
            dedupSkipCount = 0
            renderFalseCount = 0
            acqNilCount = 0
            maxTickGapMs = 0
            sourceFPSCounter.reset()
            presentedFPSCounter.reset()
            interpolatedFPSCounter.reset()
            lastAlpha = nil
            wasSuperFrameInterpolating = false
            let displayID = _displayID
            playerLock.unlock()

            if newPlayer == nil {
                driver.stop()
                view?.hasExternalDisplayLink = false
                view?.resetFrameSeed()
                view?.clearDisplayedFrame()
                view?.releasePlaybackResourcesOnExit()
            } else if oldPlayer != nil && oldPlayer != newPlayer {
                view?.resetFrameSeed()
                view?.clearDisplayedFrame()
            }
            view?.updateSubtitleOverlay(rgbaPtr: nil, width: 0, height: 0)
            if newPlayer != nil, let view = view {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        _ = view.updateDrawableSize(force: true)
                    }
                } else {
                    DispatchQueue.main.async {
                        _ = view.updateDrawableSize(force: true)
                    }
                }
                view.hasExternalDisplayLink = true
                if oldPlayer == nil {
                    driver.start(displayID: displayID) { [weak self] in
                        self?.tick()
                    }
                }
            }
        }

        public func stopDisplayLink() {
            driver.stop()
            view?.hasExternalDisplayLink = false
            playerLock.lock()
            _player = nil
            lastPts = -1.0
            lastSeededPts = -1.0
            superFrameCadence.reset()
            duplicateDetectorNeedsReset = true
            lastBufferPtr = nil
            lastObservedPixbuf = nil
            duplicateSkippedCount = 0
            lastSubSerial = UInt64.max
            lastViewportVideoW = 0
            lastViewportVideoH = 0
            lastViewportDrawableW = 0
            lastViewportDrawableH = 0
            lastViewportMetrics = (0, 0, 0, 0, 0, 0)
            playerLock.unlock()
        }

        private func tick() {
            guard tickGate.try() else { return }
            defer { tickGate.unlock() }
            playerLock.lock()
            let p = _player
            let v = self.view
            let prevPts = lastPts
            let prevBufferPtr = lastBufferPtr
            let prevSubSerial = lastSubSerial
            playerLock.unlock()
            guard let p = p, let v = v else { return }

            let liftAnimating = v.stepSubtitleLiftAnimation(dt: Float(1.0 / 60.0))
            let needsRedraw = v.needsRedrawOnSameFrame || liftAnimating
            let state = dk_player_get_state(p)
            if !needsRedraw && prevBufferPtr != nil && (state == DK_STATE_PAUSED || state == DK_STATE_ENDED) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastPausedCheckTime < 0.05 {
                    return
                }
                lastPausedCheckTime = now
            }

            let t0 = ProcessInfo.processInfo.systemUptime
            playerLock.lock()
            if _player == p {
                ticksSinceRender += 1
                if lastTickUptime > 0 {
                    let tickGap = (t0 - lastTickUptime) * 1000.0
                    if tickGap > maxTickGapMs { maxTickGapMs = tickGap }
                }
                lastTickUptime = t0
            }
            playerLock.unlock()

            var pts: Double = 0
            var colorUniforms = DKGpuColorUniforms()
            guard let unmanagedBuf = dk_player_acquire_frame(p, &pts, &colorUniforms) else {
                playerLock.lock()
                if _player == p { acqNilCount += 1 }
                playerLock.unlock()
                return
            }
            let tAcq = ProcessInfo.processInfo.systemUptime
            let pixbuf = unmanagedBuf.takeRetainedValue()
            let bufPtr = Unmanaged.passUnretained(pixbuf).toOpaque()

            let masterPos = dk_player_get_position(p)
            let subClockPts = masterPos > 0 ? masterPos : max(0.0, pts)
            let videoW = max(640, CVPixelBufferGetWidth(pixbuf))
            let videoH = max(360, CVPixelBufferGetHeight(pixbuf))
            let drawSize = v.currentDrawableSize
            playerLock.lock()
            let vpChanged = (videoW != lastViewportVideoW || videoH != lastViewportVideoH || drawSize.width != lastViewportDrawableW || drawSize.height != lastViewportDrawableH)
            var vp = lastViewportMetrics
            playerLock.unlock()
            if vpChanged {
                vp = v.subtitleViewportMetrics(videoWidth: videoW, videoHeight: videoH)
                dk_player_set_subtitle_viewport(p, vp.canvasW, vp.canvasH, Int32(videoW), Int32(videoH), vp.marginT, vp.marginB, vp.marginL, vp.marginR)
                playerLock.lock()
                if _player == p {
                    lastViewportVideoW = videoW
                    lastViewportVideoH = videoH
                    lastViewportDrawableW = drawSize.width
                    lastViewportDrawableH = drawSize.height
                    lastViewportMetrics = vp
                }
                playerLock.unlock()
            }
            var syncState = SubtitleSyncState(view: v, updatedSerial: prevSubSerial)
            withUnsafeMutablePointer(to: &syncState) { statePtr in
                dk_player_sync_subtitle_rgba(p, subClockPts, vp.canvasW, vp.canvasH, prevSubSerial, { rgba, w, h, serial, ctx in
                    guard let ctx else { return }
                    let state = ctx.assumingMemoryBound(to: SubtitleSyncState.self)
                    state.pointee.updatedSerial = serial
                    state.pointee.changed = true
                    if let rgba, w > 0, h > 0 {
                        state.pointee.view.updateSubtitleOverlay(rgbaPtr: rgba, width: Int(w), height: Int(h))
                    } else {
                        state.pointee.view.updateSubtitleOverlay(rgbaPtr: nil, width: 0, height: 0)
                    }
                }, UnsafeMutableRawPointer(statePtr))
            }
            let tSub = ProcessInfo.processInfo.systemUptime
            let subtitleChanged = syncState.changed
            if subtitleChanged {
                playerLock.lock()
                if _player == p {
                    lastSubSerial = syncState.updatedSerial
                }
                playerLock.unlock()
                var by0: Int32 = 0
                var by1: Int32 = 0
                var bch: Int32 = 0
                if dk_player_get_subtitle_vertical_bounds(p, &by0, &by1, &bch) {
                    v.updateSubtitleVerticalBounds(y0: by0, y1: by1, canvasH: bch)
                } else {
                    v.updateSubtitleVerticalBounds(y0: 0, y1: 0, canvasH: 0)
                }
                _ = v.stepSubtitleLiftAnimation(dt: Float(1.0 / 60.0))
            }

            let isNewSourceFrame = (bufPtr != prevBufferPtr) || (pts != prevPts)
            let isSeeking = dk_player_is_seeking(p)
            let isPaused = (state != DK_STATE_PLAYING)
            let playbackRate = Double(dk_player_get_rate(p))

            playerLock.lock()
            let sfMode = _superFrameMode
            let refreshPeriod = _displayRefreshPeriod
            let resetDupDetector = duplicateDetectorNeedsReset || isSeeking
            duplicateDetectorNeedsReset = false
            let shouldProbeLookahead = sfMode != .off && !isSeeking && !isPaused && isNewSourceFrame
                && superFrameCadence.isReadyForLookahead
                && !superFrameCadence.isInteriorSkippedDuplicate(pts: pts)
            let checkPrevDup = shouldProbeLookahead && superFrameCadence.isInStaticHold
            let prevPixbufForDup = checkPrevDup ? lastObservedPixbuf : nil
            if isSeeking {
                superFrameCadence.reset()
            }
            playerLock.unlock()

            if resetDupDetector {
                duplicateDetector.reset()
            }

            var lookaheadRes: DKSuperFrameDuplicateDetector.LookaheadResolution? = nil
            var isDupOfPrev = false
            if shouldProbeLookahead {
                if let prevPB = prevPixbufForDup, prevPts >= 0 {
                    isDupOfPrev = duplicateDetector.compare(prevPB, ptsA: prevPts, pixbuf, ptsB: pts)?.isDuplicate ?? false
                }
                lookaheadRes = duplicateDetector.resolveLookahead(currentPixelBuffer: pixbuf, currentPts: pts) { idx in
                    var fPts: Double = 0
                    var fColor = DKGpuColorUniforms()
                    guard let raw = dk_player_peek_future_frame(p, Int32(idx), &fPts, &fColor) else { return nil }
                    return (raw.takeRetainedValue(), fPts, fColor)
                }
            }

            playerLock.lock()
            let sfDecision = superFrameCadence.step(
                pts: pts,
                isNewFrame: isNewSourceFrame,
                masterPos: masterPos,
                uptime: t0,
                isSeeking: isSeeking,
                isPaused: isPaused,
                playbackRate: playbackRate,
                displayRefreshPeriod: refreshPeriod,
                mode: sfMode,
                lookahead: lookaheadRes?.plan,
                isDuplicateOfPrevious: isDupOfPrev
            )
            let needsPauseCatchup = isPaused && wasSuperFrameInterpolating
            if isPaused { wasSuperFrameInterpolating = false }
            playerLock.unlock()
            if isSeeking || sfDecision.needsHistoryReset {
                v.resetSuperFrameHistory()
                duplicateDetector.reset()
            }

            if (sfDecision.isSkippedDuplicateFrame || !isNewSourceFrame) && !needsPauseCatchup {
                if let alpha = sfDecision.synthesisAlpha {
                    let interpRes = v.renderInterpolatedFrame(alpha: alpha, cutSnapAlpha: sfDecision.cutSnapAlpha)
                    if interpRes.presented {
                        let now = ProcessInfo.processInfo.systemUptime
                        playerLock.lock()
                        if _player == p {
                            lastAlpha = alpha
                            wasSuperFrameInterpolating = true
                            presentedFPSCounter.record(now)
                            if interpRes.synthesized {
                                interpolatedFPSCounter.record(now)
                            }
                            if sfDecision.isSkippedDuplicateFrame {
                                duplicateSkippedCount &+= 1
                                sourceFPSCounter.record(now)
                                lastPts = pts
                                lastBufferPtr = bufPtr
                                lastObservedPixbuf = pixbuf
                            }
                        }
                        playerLock.unlock()
                        return
                    }
                }
                if !isNewSourceFrame && !subtitleChanged && !needsRedraw {
                    playerLock.lock()
                    if _player == p { dedupSkipCount += 1 }
                    playerLock.unlock()
                    return
                }
            }

            var shouldAdvanceSeed = false
            playerLock.lock()
            if _player == p && lastSeededPts != pts {
                lastSeededPts = pts
                shouldAdvanceSeed = true
            }
            playerLock.unlock()
            if shouldAdvanceSeed {
                v.advanceFrameSeed()
            }

            let lookaheadTarget: DKSuperFrameLookaheadTarget? = {
                guard sfDecision.shouldIngestLookaheadTarget,
                      let res = lookaheadRes,
                      let targetPB = res.targetPixelBuffer,
                      let targetPts = res.targetPts,
                      let targetColor = res.targetColorUniforms else { return nil }
                return DKSuperFrameLookaheadTarget(pixelBuffer: targetPB, pts: targetPts, colorUniforms: targetColor)
            }()

            let renderRes = v.renderFrame(
                pixbuf,
                colorUniforms: colorUniforms,
                isNewFrame: sfDecision.isNewSourceFrame,
                superFrame: DKSuperFrameRenderRequest(
                    shouldIngest: sfDecision.shouldIngestSourceFrame,
                    synthesisAlpha: sfDecision.synthesisAlpha,
                    cadenceBypassReason: sfDecision.bypassReason,
                    sourcePts: pts,
                    lookaheadTarget: lookaheadTarget,
                    cutSnapAlpha: sfDecision.cutSnapAlpha
                )
            )
            if renderRes.rendered {
                let tRen = ProcessInfo.processInfo.systemUptime
                var notifyCallback: (() -> Void)? = nil
                var diagCallback: ((String) -> Void)? = nil
                var diagMsg: String? = nil
                var notifyKernelFirstFrame = false
                playerLock.lock()
                if _player == p {
                    let isNewFrame = (pts != lastPts && prevPts >= 0)
                    if firstFrameRenderUptime == 0 {
                        firstFrameRenderUptime = tRen
                    }
                    let sinceFirst = tRen - firstFrameRenderUptime
                    let gapMs = lastPresentedFrameUptime > 0 ? (tRen - lastPresentedFrameUptime) * 1000.0 : 0.0
                    let acqMs = (tAcq - t0) * 1000.0
                    let subMs = (tSub - tAcq) * 1000.0
                    let renMs = (tRen - tSub) * 1000.0
                    if sinceFirst <= 3.0 && ((isNewFrame && gapMs > 95.0) || acqMs > 50.0 || subMs > 50.0 || renMs > 50.0) {
                        diagCallback = _onRenderDiagnostic
                        let skipReason = renderFalseCount > 0 ? v.lastRenderSkipReason : "-"
                        diagMsg = String(
                            format: "首播渲染卡顿诊断: gap=%.1fms maxTick=%.1fms ticks=%d dedup=%d renFalse=%d(%@) acqNil=%d acq=%.1fms sub=%.1fms ren=%.1fms pts=%.3f prevPts=%.3f master=%.3f",
                            gapMs, maxTickGapMs, ticksSinceRender, dedupSkipCount, renderFalseCount, skipReason, acqNilCount, acqMs, subMs, renMs, pts, prevPts, masterPos
                        )
                    }
                    presentedFPSCounter.record(tRen)
                    if isNewSourceFrame {
                        sourceFPSCounter.record(tRen)
                    }
                    if renderRes.synthesized {
                        interpolatedFPSCounter.record(tRen)
                        lastAlpha = sfDecision.synthesisAlpha
                        wasSuperFrameInterpolating = true
                    } else if let alpha = sfDecision.synthesisAlpha {
                        lastAlpha = alpha
                        wasSuperFrameInterpolating = true
                    } else {
                        wasSuperFrameInterpolating = false
                    }
                    if pts != lastPts || lastPresentedFrameUptime == 0 {
                        lastPresentedFrameUptime = tRen
                        ticksSinceRender = 0
                        dedupSkipCount = 0
                        renderFalseCount = 0
                        acqNilCount = 0
                        maxTickGapMs = 0
                    }
                    lastPts = pts
                    lastBufferPtr = bufPtr
                    lastObservedPixbuf = (sfMode != .off) ? pixbuf : nil
                    if !didNotifyFirstFrame {
                        didNotifyFirstFrame = true
                        notifyKernelFirstFrame = true
                        notifyCallback = _onFirstFrameRendered
                    }
                }
                playerLock.unlock()
                if notifyKernelFirstFrame {
                    dk_player_notify_metal_first_frame(p)
                }
                if let diagCallback, let diagMsg {
                    DispatchQueue.main.async {
                        diagCallback(diagMsg)
                    }
                }
                if let notifyCallback {
                    DispatchQueue.main.async {
                        notifyCallback()
                    }
                }
            } else {
                playerLock.lock()
                if _player == p { renderFalseCount += 1 }
                playerLock.unlock()
                if subtitleChanged || needsRedraw {
                    v.requestRedraw()
                }
            }
        }

        deinit {
            if let obs = redrawObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            stopDisplayLink()
        }
    }
}
