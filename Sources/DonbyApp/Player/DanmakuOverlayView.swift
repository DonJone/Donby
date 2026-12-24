import SwiftUI
import AppKit
import CoreText
import DonbyCore

// MARK: - High-Clarity CoreText Two-Pass Glyph Renderer

/// Renders crisp, cinema-grade danmaku sprites onto Retina `CGImage` textures:
/// - Resolves explicit macOS CJK PostScript fonts (default PingFangSC-Medium) instead of `.AppleSystemUIFont`
///   which shifts weights/fallbacks unpredictably inside `CATextLayer`.
/// - Two-pass CoreText drawing: Pass 1 draws a rounded outer stroke + soft shadow (`kCGTextStroke`, `lineJoin = .round`),
///   Pass 2 paints crisp un-eroded fill (`kCGTextFill`) with subpixel font smoothing disabled for transparent layers.
public enum DanmakuGlyphRenderer {
    public static func resolveFont(style: DanmakuStyleSettings) -> NSFont {
        let size = CGFloat(min(36, max(14, style.fontSize)))
        let candidates: [String]
        switch style.fontFamily {
        case .pingFang:
            switch style.fontWeight {
            case .regular: candidates = ["PingFangSC-Regular", "PingFangSC-Medium"]
            case .medium: candidates = ["PingFangSC-Medium", "PingFangSC-Regular"]
            case .semibold: candidates = ["PingFangSC-Semibold", "PingFangSC-Medium"]
            case .bold: candidates = ["PingFangSC-Semibold", "PingFangSC-Medium"]
            }
        case .yuanTi:
            switch style.fontWeight {
            case .regular: candidates = ["STYuanti-SC-Regular", "PingFangSC-Regular"]
            case .medium: candidates = ["STYuanti-SC-Regular", "STYuanti-SC-Bold", "PingFangSC-Medium"]
            case .semibold, .bold: candidates = ["STYuanti-SC-Bold", "STYuanti-SC-Regular", "PingFangSC-Semibold"]
            }
        case .heiTi:
            switch style.fontWeight {
            case .regular: candidates = ["HiraginoSansGB-W3", "STHeitiSC-Light", "PingFangSC-Regular"]
            case .medium, .semibold, .bold: candidates = ["HiraginoSansGB-W6", "STHeitiSC-Medium", "PingFangSC-Semibold"]
            }
        case .system:
            candidates = []
        }

        for psName in candidates {
            if let font = NSFont(name: psName, size: size) {
                return font
            }
        }

        let nsWeight: NSFont.Weight = switch style.fontWeight {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
        return NSFont.systemFont(ofSize: size, weight: nsWeight)
    }

    public static func renderSpriteImage(
        text: String,
        colorRGB: UInt32,
        style: DanmakuStyleSettings,
        scale: CGFloat
    ) -> (image: CGImage, logicalSize: CGSize)? {
        guard !text.isEmpty else { return nil }
        let backingScale = max(1.0, min(3.0, scale))
        let font = resolveFont(style: style)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(rawValue: kCTForegroundColorFromContextAttributeName as String): true
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        guard textWidth > 0.5, (ascent + descent) > 0.5 else { return nil }

        let strokeOuter = style.strokeStrength > 0.01
            ? CGFloat(max(0.8, style.fontSize * 0.082 * style.strokeStrength))
            : 0
        let shadowPad: CGFloat = style.shadowEnabled ? 3.5 : 1.0
        let padX = ceil(strokeOuter + shadowPad + 2.0)
        let padY = ceil(strokeOuter + shadowPad + 1.5)

        let logicalWidth = ceil(textWidth + padX * 2.0)
        let logicalHeight = ceil(ascent + descent + padY * 2.0)
        let pixelWidth = max(1, Int(ceil(logicalWidth * backingScale)))
        let pixelHeight = max(1, Int(ceil(logicalHeight * backingScale)))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        ctx.scaleBy(x: backingScale, y: backingScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        // Critical on macOS transparent layers: disable subpixel font smoothing to avoid fuzzy/fringed CJK stems
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldSmoothFonts(false)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        let baselineY = padY + descent
        let textOrigin = CGPoint(x: padX, y: baselineY)

        // Pass 1: Pure outer stroke + optional soft shadow
        if strokeOuter > 0 || style.shadowEnabled {
            ctx.saveGState()
            if style.shadowEnabled {
                let shadowColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.58])
                ctx.setShadow(offset: CGSize(width: 0, height: -1.1), blur: 2.2, color: shadowColor)
            }
            if strokeOuter > 0 {
                // Draw 2x stroke width; Pass 2 fill covers the inner half, leaving a clean pure-outer outline
                ctx.setLineWidth(strokeOuter * 2.0)
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.78])!)
                ctx.setTextDrawingMode(.stroke)
                ctx.textPosition = textOrigin
                CTLineDraw(line, ctx)
            } else {
                // Shadow-only mode (stroke disabled)
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.75])!)
                ctx.setTextDrawingMode(.fill)
                ctx.textPosition = textOrigin
                CTLineDraw(line, ctx)
            }
            ctx.restoreGState()
        }

        // Pass 2: Crisp foreground fill
        let effectiveRGB: UInt32 = style.showColor ? colorRGB : 0xFFFFFF
        let r = CGFloat((effectiveRGB >> 16) & 0xFF) / 255.0
        let g = CGFloat((effectiveRGB >> 8) & 0xFF) / 255.0
        let b = CGFloat(effectiveRGB & 0xFF) / 255.0
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [r, g, b, 1.0])!)
        ctx.setTextDrawingMode(.fill)
        ctx.textPosition = textOrigin
        CTLineDraw(line, ctx)

        guard let cgImage = ctx.makeImage() else { return nil }
        return (cgImage, CGSize(width: logicalWidth, height: logicalHeight))
    }
}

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
/// - Pre-renders crisp two-pass CoreText `CGImage` sprites once per spawned comment (~0.15ms).
/// - Hands off scrolling trajectories via `CABasicAnimation(keyPath: "position.x")` directly to the
///   macOS WindowServer GPU compositor process (120Hz ProMotion, ~0% main-thread CPU).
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

    private let spriteContainerLayer = CALayer()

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

    private static let topMargin: CGFloat = 46
    private static let bottomSafeMargin: CGFloat = 112
    private static let baseScrollDuration: Double = 9.4
    private static let staticDuration: Double = 4.2

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
        spriteContainerLayer.masksToBounds = true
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

    public override func layout() {
        super.layout()
        let size = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if spriteContainerLayer.superlayer == nil, let rootLayer = layer {
            rootLayer.addSublayer(spriteContainerLayer)
        }
        spriteContainerLayer.frame = bounds
        CATransaction.commit()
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
        let styleNeedsRespawn = (
            self.style.fontFamily != style.fontFamily ||
            self.style.fontWeight != style.fontWeight ||
            abs(self.style.fontSize - style.fontSize) > 0.1 ||
            abs(self.style.strokeStrength - style.strokeStrength) > 0.02 ||
            self.style.shadowEnabled != style.shadowEnabled ||
            self.style.showColor != style.showColor ||
            self.style.showTop != style.showTop ||
            self.style.showBottom != style.showBottom ||
            self.style.displayArea != style.displayArea ||
            abs(self.style.speed - style.speed) > 0.02
        )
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

        if !isEnabled || track == nil || (track?.comments.isEmpty ?? true) {
            stopTimer()
            clearAllSprites()
            lastObservedTime = -1
            isHidden = true
            return
        }

        isHidden = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if spriteContainerLayer.superlayer == nil, let rootLayer = layer {
            rootLayer.addSublayer(spriteContainerLayer)
        }
        if spriteContainerLayer.frame != bounds {
            spriteContainerLayer.frame = bounds
        }
        spriteContainerLayer.opacity = Float(max(0.15, min(1.0, style.opacity)))
        CATransaction.commit()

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
        recycledLayers.removeAll()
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
        let t = Timer(timeInterval: 0.18, repeats: true) { [weak self] _ in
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
        l.contentsGravity = .resizeAspect
        l.isOpaque = false
        l.magnificationFilter = .linear
        l.minificationFilter = .trilinear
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

        let currentLayerTime = spriteContainerLayer.convertTime(CACurrentMediaTime(), from: nil)

        let laneHeight = CGFloat(ceil(style.fontSize * 1.48))
        let usableScrollHeight = max(laneHeight * 3, (height - Self.topMargin - 24) * CGFloat(style.displayArea.heightFraction))
        let maxScrollLanes = max(3, min(20, Int(usableScrollHeight / laneHeight)))
        let maxConcurrent = max(12, min(80, style.maxConcurrent))
        let scrollDuration = Self.baseScrollDuration / max(0.5, min(2.0, style.speed))
        let scale = window?.backingScaleFactor ?? 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Prune expired sprites against the container layer clock so pause/resume & rate scaling match 1:1
        var writeIdx = 0
        for i in 0..<activeSprites.count {
            let sprite = activeSprites[i]
            let layerAge = currentLayerTime - sprite.layerStartTime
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

        // 2. Spawn newly arrived comments within lookahead window
        var spawnedThisTick = 0
        let maxSpawnPerTick = 8

        while nextIndex < comments.count && comments[nextIndex].timeSeconds <= now + 0.20 {
            let c = comments[nextIndex]
            nextIndex += 1

            if c.isTop && !style.showTop { continue }
            if c.isBottom && !style.showBottom { continue }

            let age = now - c.timeSeconds
            guard age >= -0.22 && age <= 0.65 else { continue }
            guard activeSprites.count < maxConcurrent, spawnedThisTick < maxSpawnPerTick else { continue }

            guard let rendered = DanmakuGlyphRenderer.renderSpriteImage(
                text: c.text,
                colorRGB: c.colorRGB,
                style: style,
                scale: scale
            ) else {
                continue
            }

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
                    currentLayerTime: currentLayerTime,
                    candidateSpeed: candidateSpeed
                )
            }

            guard let lane = chosenLane else { continue }

            let spriteLayer = dequeueLayer()
            spriteLayer.contents = rendered.image
            spriteLayer.contentsScale = scale
            spriteLayer.bounds = CGRect(origin: .zero, size: itemSize)
            spriteLayer.opacity = 1.0

            spriteContainerLayer.addSublayer(spriteLayer)

            if c.isStatic {
                let y: CGFloat = c.isBottom
                    ? max(Self.topMargin, height - Self.bottomSafeMargin - CGFloat(lane) * laneHeight)
                    : Self.topMargin + CGFloat(lane) * laneHeight
                spriteLayer.position = CGPoint(x: width * 0.5, y: y + itemSize.height * 0.5)
            } else {
                let startX = width + itemSize.width * 0.5
                let endX = -itemSize.width * 0.5 - 32
                let y = Self.topMargin + CGFloat(lane) * laneHeight + itemSize.height * 0.5
                spriteLayer.position = CGPoint(x: endX, y: y)

                let anim = CABasicAnimation(keyPath: "position.x")
                anim.fromValue = startX
                anim.toValue = endX
                anim.beginTime = currentLayerTime
                anim.duration = effectiveLife
                anim.timingFunction = CAMediaTimingFunction(name: .linear)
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
                    layerStartTime: currentLayerTime,
                    duration: effectiveLife,
                    width: itemSize.width,
                    height: itemSize.height,
                    speedPxPerSec: candidateSpeed
                )
            )
            spawnedThisTick += 1
        }

        CATransaction.commit()
    }

    private func pickScrollLane(
        maxLanes: Int,
        screenWidth: CGFloat,
        currentLayerTime: CFTimeInterval,
        candidateSpeed: CGFloat
    ) -> Int? {
        let minGap: CGFloat = 28
        let newTimeToLeftEdge = Double(screenWidth / max(1, candidateSpeed))

        for lane in 0..<maxLanes {
            var blocked = false
            for s in activeSprites where !s.isStatic && s.lane == lane {
                let sAge = max(0, currentLayerTime - s.layerStartTime)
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
