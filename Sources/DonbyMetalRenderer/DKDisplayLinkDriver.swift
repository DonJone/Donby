import AppKit
import CoreVideo

// MARK: - Display Link Driver (CVDisplayLink with Per-Display Lock & Timer Fallback)

internal final class DKDisplayLinkDriver {
    private final class CallbackToken {
        private let lock = NSLock()
        private var handler: (() -> Void)?

        init(handler: @escaping () -> Void) {
            self.handler = handler
        }

        func invoke() {
            lock.lock()
            let fn = handler
            lock.unlock()
            fn?()
        }

        func invalidate() {
            lock.lock()
            handler = nil
            lock.unlock()
        }
    }

    private static let lifecycleQueue = DispatchQueue(label: "com.donby.displaylink.lifecycle", qos: .userInitiated)

    private var displayLink: CVDisplayLink?
    private var activeToken: CallbackToken?
    private var fallbackTimer: Timer?
    private var handler: (() -> Void)?
    private var boundDisplayID: CGDirectDisplayID = 0
    private let lock = NSLock()
    private var isRunning = false

    func start(displayID: CGDirectDisplayID = 0, handler: @escaping () -> Void) {
        let oldLink: CVDisplayLink?
        let oldToken: CallbackToken?
        let oldTimer: Timer?
        lock.lock()
        oldLink = displayLink
        displayLink = nil
        oldToken = activeToken
        activeToken = nil
        oldTimer = fallbackTimer
        fallbackTimer = nil
        self.handler = handler
        self.boundDisplayID = displayID
        self.isRunning = true
        lock.unlock()

        oldToken?.invalidate()
        stopDisplayLinkAsync(oldLink, token: oldToken)
        invalidateTimer(oldTimer)

        var link: CVDisplayLink?
        let status: CVReturn
        if displayID != 0 {
            status = CVDisplayLinkCreateWithCGDisplay(displayID, &link)
        } else {
            status = CVDisplayLinkCreateWithActiveCGDisplays(&link)
        }
        if status == kCVReturnSuccess, let link = link {
            let token = CallbackToken(handler: handler)
            let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, userInfo in
                guard let userInfo = userInfo else { return kCVReturnSuccess }
                let tok = Unmanaged<CallbackToken>.fromOpaque(userInfo).takeUnretainedValue()
                tok.invoke()
                return kCVReturnSuccess
            }
            CVDisplayLinkSetOutputCallback(link, callback, Unmanaged.passUnretained(token).toOpaque())
            lock.lock()
            let stillRunning = isRunning
            if stillRunning {
                self.displayLink = link
                self.activeToken = token
            }
            lock.unlock()
            if stillRunning {
                CVDisplayLinkStart(link)
            } else {
                token.invalidate()
                stopDisplayLinkAsync(link, token: token)
            }
        } else {
            // Fallback for headless environments or when CVDisplayLink fails:
            // High-frequency 60Hz timer registered in .common mode so it never freezes
            // during window dragging or menu interactions.
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let stillRunning = self.isRunning
                self.lock.unlock()
                guard stillRunning else { return }
                let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    self?.tick()
                }
                RunLoop.main.add(timer, forMode: .common)
                self.lock.lock()
                if self.isRunning {
                    self.fallbackTimer = timer
                } else {
                    timer.invalidate()
                }
                self.lock.unlock()
            }
        }
    }

    /// Re-binds an active `CVDisplayLink` when the player window moves between monitors
    /// (e.g. 60Hz external display <-> 120Hz ProMotion built-in display).
    func setDisplayID(_ displayID: CGDirectDisplayID) {
        guard displayID != 0 else { return }
        lock.lock()
        guard isRunning, boundDisplayID != displayID, let link = displayLink else {
            boundDisplayID = displayID
            lock.unlock()
            return
        }
        boundDisplayID = displayID
        lock.unlock()
        Self.lifecycleQueue.async {
            CVDisplayLinkSetCurrentCGDisplay(link, displayID)
        }
    }

    /// Queries the nominal refresh period of the currently active display link, if known.
    func nominalRefreshPeriod() -> Double? {
        lock.lock()
        let link = displayLink
        lock.unlock()
        guard let link else { return nil }
        let nom = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
        guard (nom.flags & Int32(CVTimeFlags.isIndefinite.rawValue)) == 0,
              nom.timeScale > 0, nom.timeValue > 0 else {
            return nil
        }
        return Double(nom.timeValue) / Double(nom.timeScale)
    }

    private func tick() {
        lock.lock()
        let activeHandler = isRunning ? handler : nil
        lock.unlock()
        activeHandler?()
    }

    func stop() {
        let oldLink: CVDisplayLink?
        let oldToken: CallbackToken?
        let oldTimer: Timer?
        lock.lock()
        isRunning = false
        handler = nil
        boundDisplayID = 0
        oldLink = displayLink
        displayLink = nil
        oldToken = activeToken
        activeToken = nil
        oldTimer = fallbackTimer
        fallbackTimer = nil
        lock.unlock()

        oldToken?.invalidate()
        stopDisplayLinkAsync(oldLink, token: oldToken)
        invalidateTimer(oldTimer)
    }

    private func stopDisplayLinkAsync(_ link: CVDisplayLink?, token: CallbackToken?) {
        guard let link else { return }
        // Never call CVDisplayLinkStop synchronously on the main thread: while tick() is inside
        // Metal nextDrawable() or C++ subtitle locks, blocking main causes a CA/WindowServer deadlock.
        Self.lifecycleQueue.async {
            CVDisplayLinkStop(link)
            withExtendedLifetime((link, token)) {}
        }
    }

    private func invalidateTimer(_ timer: Timer?) {
        guard let timer else { return }
        if Thread.isMainThread {
            timer.invalidate()
        } else {
            DispatchQueue.main.async {
                timer.invalidate()
            }
        }
    }

    deinit {
        stop()
    }
}

// MARK: - Zero-Allocation Sliding-Window FPS Counter

/// Fixed-capacity ring buffer measuring exact event rate over a rolling 1-second window.
/// Used for honest, real-time `decodedSourceFPS`, `presentedTotalFPS`, and `interpolatedFPS`
/// telemetry without EMA lag across alternating real/synthesized ticks.
internal struct DKSlidingFPSCounter {
    private var ring: [Double]
    private var head: Int = 0
    private var count: Int = 0
    private let capacity: Int

    init(capacity: Int = 256) {
        self.capacity = max(16, capacity)
        self.ring = Array(repeating: 0.0, count: max(16, capacity))
    }

    mutating func reset() {
        head = 0
        count = 0
    }

    mutating func record(_ uptime: Double) {
        let idx = (head + count) % capacity
        ring[idx] = uptime
        if count < capacity {
            count += 1
        } else {
            head = (head + 1) % capacity
        }
    }

    /// Returns exact event rate over `[now - window, now]`. Drops smoothly to `0` on pause.
    mutating func rate(now: Double, window: Double = 1.0) -> Double {
        let cutoff = now - window
        while count > 0 && ring[head] < cutoff {
            head = (head + 1) % capacity
            count -= 1
        }
        guard count >= 2 else { return 0.0 }
        let oldest = ring[head]
        let newest = ring[(head + count - 1) % capacity]
        let span = max(newest - oldest, 0.25)
        // If we haven't filled a full window yet, measure over actual span so ramp-up is fast;
        // once steady (>0.75s span), divide by actual span with `count - 1` intervals.
        if now - newest > 0.5 {
            return 0.0
        }
        return Double(count - 1) / span
    }
}
