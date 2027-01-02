import AppKit
import CoreText
import DonbyCore

// MARK: - High-Clarity CoreText Two-Pass Glyph Renderer

/// Renders crisp, cinema-grade danmaku sprites onto Retina `CGImage` textures:
/// - Resolves explicit macOS CJK PostScript fonts (default PingFangSC-Medium) instead of `.AppleSystemUIFont`
///   which shifts weights/fallbacks unpredictably inside `CATextLayer`.
/// - Caches resolved `NSFont` instances and the sRGB `CGColorSpace` for low-overhead background pre-rendering.
/// - Two-pass CoreText drawing: Pass 1 draws a rounded outer stroke + soft shadow (`kCGTextStroke`, `lineJoin = .round`),
///   Pass 2 paints crisp un-eroded fill (`kCGTextFill`) with subpixel font smoothing disabled for transparent layers.
public enum DanmakuGlyphRenderer {
    private struct FontCacheKey: Hashable {
        let family: DanmakuFontFamily
        let weight: DanmakuFontWeight
        let sizeTenths: Int
    }

    private static let sRGBColorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)
    private static let fontCacheLock = NSLock()
    private static var fontCache: [FontCacheKey: NSFont] = [:]

    public static func resolveFont(style: DanmakuStyleSettings) -> NSFont {
        let size = CGFloat(min(36, max(14, style.fontSize)))
        let key = FontCacheKey(
            family: style.fontFamily,
            weight: style.fontWeight,
            sizeTenths: Int((size * 10.0).rounded())
        )
        fontCacheLock.lock()
        if let cached = fontCache[key] {
            fontCacheLock.unlock()
            return cached
        }
        fontCacheLock.unlock()

        let resolved = lookupFont(family: style.fontFamily, weight: style.fontWeight, size: size)
        fontCacheLock.lock()
        if fontCache.count >= 32 {
            fontCache.removeAll(keepingCapacity: true)
        }
        fontCache[key] = resolved
        fontCacheLock.unlock()
        return resolved
    }

    private static func lookupFont(
        family: DanmakuFontFamily,
        weight: DanmakuFontWeight,
        size: CGFloat
    ) -> NSFont {
        let candidates: [String]
        switch family {
        case .pingFang:
            switch weight {
            case .regular: candidates = ["PingFangSC-Regular", "PingFangSC-Medium"]
            case .medium: candidates = ["PingFangSC-Medium", "PingFangSC-Regular"]
            case .semibold, .bold: candidates = ["PingFangSC-Semibold", "PingFangSC-Medium"]
            }
        case .yuanTi:
            switch weight {
            case .regular: candidates = ["STYuanti-SC-Regular", "PingFangSC-Regular"]
            case .medium: candidates = ["STYuanti-SC-Regular", "STYuanti-SC-Bold", "PingFangSC-Medium"]
            case .semibold, .bold: candidates = ["STYuanti-SC-Bold", "STYuanti-SC-Regular", "PingFangSC-Semibold"]
            }
        case .heiTi:
            switch weight {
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

        let nsWeight: NSFont.Weight = switch weight {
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

        guard let colorSpace = sRGBColorSpace,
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
