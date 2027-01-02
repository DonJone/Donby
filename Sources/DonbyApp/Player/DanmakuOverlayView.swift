import SwiftUI
import AppKit
import QuartzCore
import DonbyCore

// MARK: - SwiftUI Bridge for Live GPU Danmaku Overlay

public struct DanmakuLiveOverlayView: NSViewRepresentable {
    public let track: DanmakuTrack?
    public let isEnabled: Bool
    public let isPlaying: Bool
    public let playbackRate: Double
    public let style: DanmakuStyleSettings
    public let timeOffsetSeconds: Double
    public let seekGeneration: Int
    public let timeProvider: () -> (baseTime: Double, baseUptime: TimeInterval)

    public init(
        track: DanmakuTrack?,
        isEnabled: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        style: DanmakuStyleSettings,
        timeOffsetSeconds: Double = 0,
        seekGeneration: Int = 0,
        timeProvider: @escaping () -> (baseTime: Double, baseUptime: TimeInterval)
    ) {
        self.track = track
        self.isEnabled = isEnabled
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
        self.style = style
        self.timeOffsetSeconds = timeOffsetSeconds
        self.seekGeneration = seekGeneration
        self.timeProvider = timeProvider
    }

    public func makeNSView(context: Context) -> DanmakuSpriteHostView {
        let view = DanmakuSpriteHostView()
        view.configure(
            track: track,
            isEnabled: isEnabled,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            style: style,
            timeOffsetSeconds: timeOffsetSeconds,
            seekGeneration: seekGeneration,
            timeProvider: timeProvider
        )
        return view
    }

    public func updateNSView(_ nsView: DanmakuSpriteHostView, context: Context) {
        nsView.configure(
            track: track,
            isEnabled: isEnabled,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            style: style,
            timeOffsetSeconds: timeOffsetSeconds,
            seekGeneration: seekGeneration,
            timeProvider: timeProvider
        )
    }

    public static func dismantleNSView(_ nsView: DanmakuSpriteHostView, coordinator: ()) {
        nsView.shutdown()
    }
}

// MARK: - Hardware-Composited GPU Danmaku Host View

/// Hardware-composited CoreAnimation `CALayer` danmaku renderer:
/// - Pre-renders crisp two-pass CoreText `CGImage` sprites off the main thread into a bounded cache.
/// - Disables container group opacity (applying opacity per sprite) to avoid full-screen offscreen passes over Metal video.
/// - Hands off scrolling trajectories via `CABasicAnimation(keyPath: "position.x")` with explicit `preferredFrameRateRange`
///   so macOS ProMotion never throttles danmaku scrolling down to video frame rate.
/// - Uses physics-aware lane collision avoidance to prevent faster long comments from overtaking shorter ones.
public final class DanmakuSpriteHostView: NSView {
    private struct ActiveSprite {
        let layer: CALayer
        let lane: Int
        let isStatic: Bool
        let isBottom: Bool
        let startTime: Double
        let layerStartTime: CFTimeInterval
        let duration: Double
        let width: CGFloat
        let height: CGFloat
        let speedPxPerSec: CGFloat
    }

    private struct SpriteCacheKey: Hashable, Sendable {
        let text: String
        let effectiveRGB: UInt32
    }

    private struct RenderedSprite: Sendable {
        let image: CGImage
        let logicalSize: CGSize
    }

    private let spriteContainerLayer = CALayer()
    private let prerenderQueue = DispatchQueue(label: "com.donby.danmaku.prerender", qos: .userInitiated)

    private var track: DanmakuTrack?
    private var trackRevision: UInt64 = 0
    private var isDanmakuEnabled: Bool = false
    private var isPlaying: Bool = false
    private var isLayerPaused: Bool = false
    private var playbackRate: Double = 1.0
    private var style: DanmakuStyleSettings = .default
    private var timeOffsetSeconds: Double = 0.0
    private var lastSeekGeneration: Int = -1
    private var timeProvider: (() -> (baseTime: Double, baseUptime: TimeInterval))?

    private var timer: Timer?
    private var nextIndex: Int = 0
    private var lastObservedTime: Double = -1
    private var activeSprites: [ActiveSprite] = []
    private var recycledLayers: [CALayer] = []
    private var lastLayoutSize: CGSize = .zero

    private var spriteCache: [SpriteCacheKey: RenderedSprite] = [:]
    private var spriteCacheOrder: [SpriteCacheKey] = []
    private var inFlightKeys: Set<SpriteCacheKey> = []
    private var renderGeneration: UInt64 = 0
    private var cachedRenderScale: CGFloat = 2.0

    private static let topMargin: CGFloat = 46
    private static let bottomSafeMargin: CGFloat = 112
    private static let staticDuration: Double = 4.2
    private static let tickInterval: TimeInterval = 0.06
    private static let spawnLookaheadSeconds: Double = 0.08
    private static let prefetchHorizonSeconds: Double = 2.5
    private static let maxPrefetchBatch: Int = 24
    private static let maxCachedSprites: Int = 96
    private static let maxSyncRendersPerTick: Int = 2

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        canDrawSubviewsIntoLayer = false
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor
        spriteContainerLayer.masksToBounds = true
        spriteContainerLayer.allowsGroupOpacity = false
        spriteContainerLayer.opacity = 1.0
        spriteContainerLayer.backgroundColor = NSColor.clear.cgColor
        spriteContainerLayer.frame = bounds
        layer?.addSublayer(spriteContainerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = currentBackingScale()
        if abs(scale - cachedRenderScale) > 0.01 {
            cachedRenderScale = scale
            invalidateRenderCache()
        }
    }

    public override func layout() {
        super.layout()
        let size = bounds.size
        if spriteContainerLayer.superlayer == nil || spriteContainerLayer.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if spriteContainerLayer.superlayer == nil, let rootLayer = layer {
                rootLayer.addSublayer(spriteContainerLayer)
            }
            spriteContainerLayer.frame = bounds
            CATransaction.commit()
        }
        if lastLayoutSize != .zero,
           (abs(lastLayoutSize.width - size.width) > 4 || abs(lastLayoutSize.height - size.height) > 4) {
            clearAllSprites()
            lastObservedTime = -1
        }
        lastLayoutSize = size
    }

    public func configure(
        track: DanmakuTrack?,
        isEnabled: Bool,
        isPlaying: Bool,
        playbackRate: Double,
        style: DanmakuStyleSettings,
        timeOffsetSeconds: Double,
        seekGeneration: Int = 0,
        timeProvider: @escaping () -> (baseTime: Double, baseUptime: TimeInterval)
    ) {
        let newRev = track?.revision ?? 0
        let trackChanged = (newRev != trackRevision)
        let glyphStyleChanged = (
            self.style.fontFamily != style.fontFamily ||
            self.style.fontWeight != style.fontWeight ||
            abs(self.style.fontSize - style.fontSize) > 0.1 ||
            abs(self.style.strokeStrength - style.strokeStrength) > 0.02 ||
            self.style.shadowEnabled != style.shadowEnabled ||
            self.style.showColor != style.showColor
        )
        let styleNeedsRespawn = (
            glyphStyleChanged ||
            self.style.showTop != style.showTop ||
            self.style.showBottom != style.showBottom ||
            self.style.displayArea != style.displayArea ||
            abs(self.style.speed - style.speed) > 0.02
        )
        let opacityChanged = abs(self.style.opacity - style.opacity) > 0.005
        let offsetChanged = abs(self.timeOffsetSeconds - timeOffsetSeconds) > 0.01
        let didSeek = (lastSeekGeneration != -1 && seekGeneration != lastSeekGeneration)
        lastSeekGeneration = seekGeneration

        self.track = track
        self.trackRevision = newRev
        self.isDanmakuEnabled = isEnabled
        self.isPlaying = isPlaying
        self.playbackRate = max(0.25, playbackRate)
        self.style = style
        self.timeOffsetSeconds = timeOffsetSeconds
        self.timeProvider = timeProvider

        if glyphStyleChanged || trackChanged {
            invalidateRenderCache()
        }

        if !isEnabled || track == nil || (track?.comments.isEmpty ?? true) {
            stopTimer()
            clearAllSprites()
            invalidateRenderCache()
            lastObservedTime = -1
            if !isHidden { isHidden = true }
            return
        }

        if isHidden { isHidden = false }

        let needsContainerAttach = (spriteContainerLayer.superlayer == nil)
        let needsContainerResize = (spriteContainerLayer.frame != bounds)
        if needsContainerAttach || needsContainerResize || opacityChanged {
            let targetOpacity = effectiveSpriteOpacity()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsContainerAttach, let rootLayer = layer {
                rootLayer.addSublayer(spriteContainerLayer)
            }
            if needsContainerResize {
                spriteContainerLayer.frame = bounds
            }
            if opacityChanged {
                for s in activeSprites {
                    s.layer.opacity = targetOpacity
                }
            }
            CATransaction.commit()
        }

        if trackChanged || styleNeedsRespawn || offsetChanged || didSeek {
            clearAllSprites()
            lastObservedTime = -1
        }

        if isPlaying {
            resumeHostLayerIfNeeded()
            startTimerIfNeeded()
        } else {
            pauseHostLayerIfNeeded()
            stopTimer()
        }
    }

    public func shutdown() {
        stopTimer()
        clearAllSprites()
        invalidateRenderCache()
        recycledLayers.removeAll()
    }

    private func currentBackingScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func effectiveSpriteOpacity() -> Float {
        Float(max(0.15, min(1.0, style.opacity)))
    }

    private func preferredScrollFrameRateRange() -> CAFrameRateRange {
        let maxFPS = Float(max(60, window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60))
        // Keep ProMotion displays locked in high-refresh mode instead of dropping to 24/30/48Hz video cadence.
        let minFPS: Float = maxFPS >= 120 ? 80 : maxFPS
        return CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
    }

    private func invalidateRenderCache() {
        renderGeneration &+= 1
        spriteCache.removeAll(keepingCapacity: true)
        spriteCacheOrder.removeAll(keepingCapacity: true)
        inFlightKeys.removeAll(keepingCapacity: true)
    }

    private func storeCachedSprite(_ rendered: RenderedSprite, for key: SpriteCacheKey) {
        if spriteCache[key] == nil {
            spriteCacheOrder.append(key)
        }
        spriteCache[key] = rendered
        while spriteCacheOrder.count > Self.maxCachedSprites {
            let oldest = spriteCacheOrder.removeFirst()
            spriteCache.removeValue(forKey: oldest)
        }
    }

    private func schedulePrefetch(comments: [DanmakuComment], fromIndex: Int, now: Double, scale: CGFloat) {
        let horizon = now + Self.prefetchHorizonSeconds
        let currentStyle = style
        var batch: [(key: SpriteCacheKey, text: String, colorRGB: UInt32)] = []
        batch.reserveCapacity(8)

        var idx = fromIndex
        while idx < comments.count && comments[idx].timeSeconds <= horizon && batch.count < Self.maxPrefetchBatch {
            let c = comments[idx]
            idx += 1
            if c.isTop && !currentStyle.showTop { continue }
            if c.isBottom && !currentStyle.showBottom { continue }
            let effectiveRGB: UInt32 = currentStyle.showColor ? c.colorRGB : 0xFFFFFF
            let key = SpriteCacheKey(text: c.text, effectiveRGB: effectiveRGB)
            if spriteCache[key] != nil || inFlightKeys.contains(key) { continue }
            inFlightKeys.insert(key)
            batch.append((key: key, text: c.text, colorRGB: c.colorRGB))
        }

        guard !batch.isEmpty else { return }
        let gen = renderGeneration
        prerenderQueue.async { [weak self] in
            var chunk: [(SpriteCacheKey, RenderedSprite?)] = []
            chunk.reserveCapacity(4)

            func flushChunk() {
                guard !chunk.isEmpty else { return }
                let delivered = chunk
                chunk.removeAll(keepingCapacity: true)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.renderGeneration == gen else { return }
                    for (key, rendered) in delivered {
                        self.inFlightKeys.remove(key)
                        if let rendered {
                            self.storeCachedSprite(rendered, for: key)
                        }
                    }
                }
            }

            for item in batch {
                let rendered = DanmakuGlyphRenderer.renderSpriteImage(
                    text: item.text,
                    colorRGB: item.colorRGB,
                    style: currentStyle,
                    scale: scale
                ).map { RenderedSprite(image: $0.image, logicalSize: $0.logicalSize) }
                chunk.append((item.key, rendered))
                if chunk.count >= 4 {
                    flushChunk()
                }
            }
            flushChunk()
        }
    }

    private func pauseHostLayerIfNeeded() {
        guard !isLayerPaused else { return }
        let pausedLocalTime = spriteContainerLayer.convertTime(CACurrentMediaTime(), from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spriteContainerLayer.speed = 0.0
        spriteContainerLayer.beginTime = 0.0
        spriteContainerLayer.timeOffset = pausedLocalTime
        CATransaction.commit()
        isLayerPaused = true
    }

    private func resumeHostLayerIfNeeded() {
        let targetSpeed = Float(playbackRate)
        let nowMedia = CACurrentMediaTime()
        let parentNow = spriteContainerLayer.superlayer?.convertTime(nowMedia, from: nil) ?? nowMedia
        if isLayerPaused {
            let pausedLocalTime = spriteContainerLayer.timeOffset
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            spriteContainerLayer.speed = targetSpeed
            spriteContainerLayer.beginTime = parentNow
            spriteContainerLayer.timeOffset = pausedLocalTime
            CATransaction.commit()
            isLayerPaused = false
        } else if abs(spriteContainerLayer.speed - targetSpeed) > 0.001 {
            let currentLocalTime = spriteContainerLayer.convertTime(nowMedia, from: nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            spriteContainerLayer.speed = targetSpeed
            spriteContainerLayer.beginTime = parentNow
            spriteContainerLayer.timeOffset = currentLocalTime
            CATransaction.commit()
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func dequeueLayer() -> CALayer {
        if let reused = recycledLayers.popLast() {
            reused.removeAllAnimations()
            return reused
        }
        let l = CALayer()
        l.contentsGravity = .resize
        l.isOpaque = false
        l.allowsEdgeAntialiasing = false
        l.magnificationFilter = .linear
        l.minificationFilter = .linear
        return l
    }

    private func recycleLayer(_ l: CALayer) {
        l.removeAllAnimations()
        l.contents = nil
        l.removeFromSuperlayer()
        if recycledLayers.count < max(36, style.maxConcurrent) {
            recycledLayers.append(l)
        }
    }

    private func clearAllSprites() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for s in activeSprites {
            recycleLayer(s.layer)
        }
        CATransaction.commit()
        activeSprites.removeAll(keepingCapacity: true)
    }

    private func currentDanmakuTime() -> Double {
        guard let provider = timeProvider else { return 0 }
        let sample = provider()
        let dt = isPlaying ? max(0, min(0.35, ProcessInfo.processInfo.systemUptime - sample.baseUptime)) : 0
        return max(0, sample.baseTime + dt * playbackRate + timeOffsetSeconds)
    }

    private func lowerBound(comments: [DanmakuComment], time: Double) -> Int {
        var lo = 0
        var hi = comments.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if comments[mid].timeSeconds < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func tick() {
        guard isDanmakuEnabled, isPlaying, let comments = track?.comments, !comments.isEmpty else {
            return
        }
        let width = bounds.width
        let height = bounds.height
        guard width > 60, height > 60 else { return }

        let rawNow = currentDanmakuTime()
        let now: Double

        // Detect untracked large jump or initial positioning -> O(log N) jump.
        // Small post-resume clock settle dips (< 2.0s) stay monotonic without wiping active sprites.
        if lastObservedTime < 0 || rawNow < lastObservedTime - 2.0 || (rawNow - lastObservedTime) > 3.5 {
            clearAllSprites()
            now = rawNow
            nextIndex = lowerBound(comments: comments, time: max(0, now - 0.15))
        } else {
            now = max(rawNow, lastObservedTime)
        }
        lastObservedTime = now

        let scale = currentBackingScale()
        if abs(scale - cachedRenderScale) > 0.01 {
            cachedRenderScale = scale
            invalidateRenderCache()
        }

        let pruneLayerTime = spriteContainerLayer.convertTime(CACurrentMediaTime(), from: nil)
        let laneHeight = CGFloat(ceil(style.fontSize * 1.48))
        let usableScrollHeight = max(laneHeight * 3, (height - Self.topMargin - 24) * CGFloat(style.displayArea.heightFraction))
        let maxScrollLanes = max(3, min(20, Int(usableScrollHeight / laneHeight)))
        let maxConcurrent = max(12, min(80, style.maxConcurrent))
        let scrollDuration = style.scrollDuration
        let spriteOpacity = effectiveSpriteOpacity()
        let frameRateRange = preferredScrollFrameRateRange()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Prune expired sprites against the container layer clock so pause/resume & rate scaling match 1:1
        var writeIdx = 0
        for i in 0..<activeSprites.count {
            let sprite = activeSprites[i]
            let layerAge = pruneLayerTime - sprite.layerStartTime
            if layerAge > sprite.duration + 0.15 {
                recycleLayer(sprite.layer)
                continue
            }
            activeSprites[writeIdx] = sprite
            writeIdx += 1
        }
        if writeIdx < activeSprites.count {
            activeSprites.removeSubrange(writeIdx..<activeSprites.count)
        }

        // 2. Spawn newly arrived comments within tight lookahead window, preferring background pre-rendered sprites
        var spawnedThisTick = 0
        var syncRendersThisTick = 0
        let maxSpawnPerTick = 6

        while nextIndex < comments.count && comments[nextIndex].timeSeconds <= now + Self.spawnLookaheadSeconds {
            let c = comments[nextIndex]

            if (c.isTop && !style.showTop) || (c.isBottom && !style.showBottom) {
                nextIndex += 1
                continue
            }

            let age = now - c.timeSeconds
            guard age >= -(Self.spawnLookaheadSeconds + 0.02) && age <= 0.65 else {
                nextIndex += 1
                continue
            }
            guard activeSprites.count < maxConcurrent, spawnedThisTick < maxSpawnPerTick else {
                nextIndex += 1
                continue
            }

            let effectiveRGB: UInt32 = style.showColor ? c.colorRGB : 0xFFFFFF
            let cacheKey = SpriteCacheKey(text: c.text, effectiveRGB: effectiveRGB)
            let rendered: RenderedSprite
            if let cached = spriteCache[cacheKey] {
                rendered = cached
            } else {
                if syncRendersThisTick >= Self.maxSyncRendersPerTick {
                    // Defer remaining cold-cache misses to next 60ms tick so background prefetch lands without stalling main thread.
                    break
                }
                guard let fresh = DanmakuGlyphRenderer.renderSpriteImage(
                    text: c.text,
                    colorRGB: c.colorRGB,
                    style: style,
                    scale: scale
                ) else {
                    nextIndex += 1
                    continue
                }
                syncRendersThisTick += 1
                rendered = RenderedSprite(image: fresh.image, logicalSize: fresh.logicalSize)
                storeCachedSprite(rendered, for: cacheKey)
            }
            nextIndex += 1

            let liveLayerTime = spriteContainerLayer.convertTime(CACurrentMediaTime(), from: nil)
            let spawnLead = c.isStatic ? 0.0 : max(0.0, min(Self.spawnLookaheadSeconds, c.timeSeconds - now))
            let spriteBeginTime = liveLayerTime + spawnLead

            let itemSize = rendered.logicalSize
            let effectiveLife = c.isStatic ? Self.staticDuration : scrollDuration
            let totalDistance = width + itemSize.width + 32
            let candidateSpeed = totalDistance / CGFloat(effectiveLife)

            let chosenLane: Int?
            if c.isStatic {
                let isBottom = c.isBottom
                var occupied = Set<Int>()
                for s in activeSprites where s.isStatic && s.isBottom == isBottom {
                    occupied.insert(s.lane)
                }
                chosenLane = (0..<5).first(where: { !occupied.contains($0) })
            } else {
                chosenLane = pickScrollLane(
                    maxLanes: maxScrollLanes,
                    screenWidth: width,
                    referenceLayerTime: spriteBeginTime,
                    candidateSpeed: candidateSpeed
                )
            }

            guard let lane = chosenLane else { continue }

            let spriteLayer = dequeueLayer()
            spriteLayer.contents = rendered.image
            spriteLayer.contentsScale = scale
            spriteLayer.bounds = CGRect(origin: .zero, size: itemSize)
            spriteLayer.opacity = spriteOpacity

            spriteContainerLayer.addSublayer(spriteLayer)

            if c.isStatic {
                let rawY: CGFloat = c.isBottom
                    ? max(Self.topMargin, height - Self.bottomSafeMargin - CGFloat(lane) * laneHeight)
                    : Self.topMargin + CGFloat(lane) * laneHeight
                let y = round((rawY + itemSize.height * 0.5) * scale) / scale
                spriteLayer.position = CGPoint(x: width * 0.5, y: y)
            } else {
                let startX = width + itemSize.width * 0.5
                let endX = -itemSize.width * 0.5 - 32
                let rawY = Self.topMargin + CGFloat(lane) * laneHeight + itemSize.height * 0.5
                let y = round(rawY * scale) / scale
                spriteLayer.position = CGPoint(x: endX, y: y)

                let anim = CABasicAnimation(keyPath: "position.x")
                anim.fromValue = startX
                anim.toValue = endX
                anim.beginTime = spriteBeginTime
                anim.duration = effectiveLife
                anim.timingFunction = CAMediaTimingFunction(name: .linear)
                anim.preferredFrameRateRange = frameRateRange
                anim.isRemovedOnCompletion = false
                anim.fillMode = .both
                spriteLayer.add(anim, forKey: "danmakuScroll")
            }

            activeSprites.append(
                ActiveSprite(
                    layer: spriteLayer,
                    lane: lane,
                    isStatic: c.isStatic,
                    isBottom: c.isBottom,
                    startTime: now,
                    layerStartTime: spriteBeginTime,
                    duration: effectiveLife,
                    width: itemSize.width,
                    height: itemSize.height,
                    speedPxPerSec: candidateSpeed
                )
            )
            spawnedThisTick += 1
        }

        CATransaction.commit()

        schedulePrefetch(comments: comments, fromIndex: nextIndex, now: now, scale: scale)
    }

    private func pickScrollLane(
        maxLanes: Int,
        screenWidth: CGFloat,
        referenceLayerTime: CFTimeInterval,
        candidateSpeed: CGFloat
    ) -> Int? {
        let minGap: CGFloat = 28
        let newTimeToLeftEdge = Double(screenWidth / max(1, candidateSpeed))

        for lane in 0..<maxLanes {
            var blocked = false
            for s in activeSprites where !s.isStatic && s.lane == lane {
                let sAge = max(0, referenceLayerTime - s.layerStartTime)
                let sProgress = CGFloat(min(1.0, sAge / max(0.1, s.duration)))
                let leftX = screenWidth - sProgress * (screenWidth + s.width + 32)
                let rightEdge = leftX + s.width

                // 1. Tail of previous comment has not cleared right edge with safety gap
                if rightEdge > screenWidth - minGap {
                    blocked = true
                    break
                }
                // 2. Overtake check: if new comment is faster, ensure it won't catch previous tail before left edge
                if candidateSpeed > s.speedPxPerSec {
                    let prevRemainingTimeToClearLeft = Double(max(0, rightEdge) / max(1, s.speedPxPerSec))
                    if prevRemainingTimeToClearLeft > newTimeToLeftEdge {
                        blocked = true
                        break
                    }
                }
            }
            if !blocked {
                return lane
            }
        }
        return nil
    }
}

// MARK: - Live Style Preview (Used in SettingsView)

public struct DanmakuStylePreviewCanvas: View {
    public let style: DanmakuStyleSettings
    @Environment(\.displayScale) private var displayScale

    public init(style: DanmakuStyleSettings) {
        self.style = style
    }

    public var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(white: 0.09),
                    Color(white: 0.13),
                    Color(white: 0.07)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    Color.white.opacity(0.06),
                    Color.clear
                ],
                center: .center,
                startRadius: 10,
                endRadius: 260
            )

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    spriteImageView(L10n.t("danmaku.player.preview.sample_1", "前方高能名场面"), colorRGB: 0xFFFFFF)
                    Spacer()
                }
                HStack {
                    Spacer()
                    spriteImageView(L10n.t("danmaku.player.preview.sample_2", "这段配乐太绝了"), colorRGB: 0xF5D061)
                }
                if style.showTop {
                    HStack {
                        Spacer()
                        spriteImageView(L10n.t("danmaku.player.preview.sample_3", "经典永不过时"), colorRGB: 0xFFFFFF)
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .opacity(style.opacity)
        }
        .frame(height: 112)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
        )
    }

    @ViewBuilder
    private func spriteImageView(_ text: String, colorRGB: UInt32) -> some View {
        if let rendered = DanmakuGlyphRenderer.renderSpriteImage(
            text: text,
            colorRGB: colorRGB,
            style: style,
            scale: max(2.0, displayScale)
        ) {
            Image(decorative: rendered.image, scale: max(2.0, displayScale))
                .interpolation(.high)
        } else {
            Text(text)
                .foregroundStyle(.white)
        }
    }
}
