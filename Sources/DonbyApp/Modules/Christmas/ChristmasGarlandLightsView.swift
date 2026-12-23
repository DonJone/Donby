#if DONBY_CHRISTMAS_MODULE
import SwiftUI
import DonbyCore

// MARK: - Top Pine Garland, Center Pine Wreath & Vivid Red-Green-Gold Christmas Lights

/// Tailored top-edge pine garland (`y = 0...10pt`) with crimson velvet bows, center pine wreath,
/// and vivid, plump jewel-like Red / Green / Gold glowing Christmas glass bulbs that read clearly
/// on both Light Frosted and Dark themes while keeping macOS traffic lights (`x >= 80`) and toolbar
/// icons unobstructed.
struct ChristmasTopGarlandAndLightsView: View {
    let time: TimeInterval
    let palette: ChristmasLightPalette
    let isLightMode: Bool
    let snowBuildup: Double

    var body: some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { context, size in
            guard size.width > 200, size.height > 80 else { return }

            let startX: Double = 80.0
            let endX: Double = size.width - 10.0
            let span = endX - startX
            guard span > 120 else { return }

            let swagCount = max(3, Int(round(span / 225.0)))
            let swagWidth = span / Double(swagCount)

            // 1. Lush tailored evergreen pine garland (`y = 0...9pt`) giving rich contrast behind lights
            drawTailoredPineGarland(context: &context, startX: startX, swagCount: swagCount, swagWidth: swagWidth)

            // 2. Vivid glowing Red / Green / Gold teardrop glass bulbs (`~8.6 x 12.2pt`)
            drawFestiveStringLights(context: &context, startX: startX, swagCount: swagCount, swagWidth: swagWidth)

            // 3. Crimson velvet ribbon bows & holly berries at swag tie-points + center miniature Pine Wreath
            let centerIndex = swagCount / 2
            for i in 0...swagCount {
                let anchorX = startX + Double(i) * swagWidth
                if i == centerIndex && swagCount >= 3 {
                    drawMiniTopPineWreath(context: &context, center: CGPoint(x: anchorX, y: 12.5))
                } else {
                    let isEnd = (i == 0 || i == swagCount)
                    drawCrimsonBowAndHolly(
                        context: &context,
                        center: CGPoint(x: anchorX, y: isEnd ? 6.0 : 6.8),
                        scale: isEnd ? 0.88 : 1.04
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func swagPoint(swagIndex: Int, t: Double, startX: Double, swagWidth: Double, topY: Double, sag: Double) -> CGPoint {
        let x = startX + (Double(swagIndex) + t) * swagWidth
        let dip = 4.0 * t * (1.0 - t) * sag
        return CGPoint(x: x, y: topY + dip)
    }

    private func drawTailoredPineGarland(
        context: inout GraphicsContext,
        startX: Double,
        swagCount: Int,
        swagWidth: Double
    ) {
        let deepPine = Color(red: 0.06, green: 0.22, blue: 0.14)
        let midPine = Color(red: 0.12, green: 0.39, blue: 0.24)
        let brightPine = Color(red: 0.19, green: 0.54, blue: 0.33)

        var spine = Path()
        var darkNeedles = Path()
        var midNeedles = Path()
        var brightNeedles = Path()
        var snowFrost = Path()

        for s in 0..<swagCount {
            let p0 = swagPoint(swagIndex: s, t: 0, startX: startX, swagWidth: swagWidth, topY: 3.0, sag: 5.5)
            let p1 = swagPoint(swagIndex: s, t: 1, startX: startX, swagWidth: swagWidth, topY: 3.0, sag: 5.5)
            let ctrl = CGPoint(x: (p0.x + p1.x) * 0.5, y: 3.0 + 11.0)
            if s == 0 { spine.move(to: p0) }
            spine.addQuadCurve(to: p1, control: ctrl)

            let steps = max(20, Int(swagWidth / 7.5))
            for k in 0...steps {
                let t = Double(k) / Double(steps)
                let pt = swagPoint(swagIndex: s, t: t, startX: startX, swagWidth: swagWidth, topY: 3.0, sag: 5.5)
                let slope = (1.0 - 2.0 * t) * 4.0 * 5.5 / swagWidth
                let tangent = atan(slope)
                let hash = sin(Double(s * 83 + k * 29) * 1.61)
                let needleLen = 4.8 + abs(hash) * 2.8

                for side in [-1.0, 1.0] {
                    let spread = tangent + side * (0.76 + hash * 0.24)
                    let tip = CGPoint(
                        x: pt.x + cos(spread) * needleLen,
                        y: max(0.4, pt.y + sin(spread) * needleLen * (side < 0 ? 0.45 : 0.90))
                    )
                    if k % 3 == 0 {
                        darkNeedles.move(to: pt)
                        darkNeedles.addLine(to: tip)
                    } else if k % 3 == 1 {
                        midNeedles.move(to: pt)
                        midNeedles.addLine(to: tip)
                    } else {
                        brightNeedles.move(to: pt)
                        brightNeedles.addLine(to: tip)
                    }
                }

                if snowBuildup > 0.15 && k % 4 == 2 && t > 0.1 && t < 0.9 {
                    let pw = (5.4 + abs(hash) * 3.6) * snowBuildup
                    let ph = 2.0 * snowBuildup
                    snowFrost.addEllipse(in: CGRect(x: pt.x - pw * 0.5, y: max(0.3, pt.y - ph - 0.3), width: pw, height: ph))
                }
            }
        }

        context.stroke(spine, with: .color(deepPine), style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
        context.stroke(darkNeedles, with: .color(deepPine.opacity(0.96)), style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
        context.stroke(midNeedles, with: .color(midPine.opacity(0.96)), style: StrokeStyle(lineWidth: 1.55, lineCap: .round))
        context.stroke(brightNeedles, with: .color(brightPine.opacity(0.90)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        if snowBuildup > 0.15 {
            context.fill(snowFrost, with: .color(Color.white))
        }
    }

    private func drawFestiveStringLights(
        context: inout GraphicsContext,
        startX: Double,
        swagCount: Int,
        swagWidth: Double
    ) {
        let bulbTriplets: [(core: Color, main: Color, rim: Color)] = {
            switch palette {
            case .classic:
                return [
                    (
                        core: Color(red: 1.00, green: 0.74, blue: 0.72),
                        main: Color(red: 0.94, green: 0.13, blue: 0.20),
                        rim: Color(red: 0.62, green: 0.04, blue: 0.10)
                    ),
                    (
                        core: Color(red: 1.00, green: 0.96, blue: 0.76),
                        main: Color(red: 0.98, green: 0.68, blue: 0.08),
                        rim: Color(red: 0.72, green: 0.42, blue: 0.02)
                    ),
                    (
                        core: Color(red: 0.72, green: 1.00, blue: 0.82),
                        main: Color(red: 0.07, green: 0.72, blue: 0.34),
                        rim: Color(red: 0.03, green: 0.42, blue: 0.18)
                    )
                ]
            case .warmGold:
                return [
                    (
                        core: Color(red: 1.00, green: 0.98, blue: 0.84),
                        main: Color(red: 0.98, green: 0.74, blue: 0.16),
                        rim: Color(red: 0.72, green: 0.45, blue: 0.04)
                    ),
                    (
                        core: Color(red: 1.00, green: 0.93, blue: 0.72),
                        main: Color(red: 0.94, green: 0.56, blue: 0.10),
                        rim: Color(red: 0.66, green: 0.34, blue: 0.02)
                    )
                ]
            }
        }()

        var cord = Path()
        for s in 0..<swagCount {
            let p0 = swagPoint(swagIndex: s, t: 0, startX: startX, swagWidth: swagWidth, topY: 4.8, sag: 6.2)
            let p1 = swagPoint(swagIndex: s, t: 1, startX: startX, swagWidth: swagWidth, topY: 4.8, sag: 6.2)
            let ctrl = CGPoint(x: (p0.x + p1.x) * 0.5, y: 4.8 + 12.4)
            if s == 0 { cord.move(to: p0) }
            cord.addQuadCurve(to: p1, control: ctrl)
        }
        context.stroke(
            cord,
            with: .color(Color(red: 0.07, green: 0.18, blue: 0.11).opacity(0.92)),
            style: StrokeStyle(lineWidth: 1.45, lineCap: .round)
        )

        let bulbsPerSwag = max(5, Int(round(swagWidth / 39.0)))
        var globalIdx = 0

        for s in 0..<swagCount {
            for b in 1..<bulbsPerSwag {
                let t = Double(b) / Double(bulbsPerSwag)
                let pt = swagPoint(swagIndex: s, t: t, startX: startX, swagWidth: swagWidth, topY: 4.8, sag: 6.2)
                let c = bulbTriplets[globalIdx % bulbTriplets.count]

                let phase = Double(globalIdx) * 1.25
                let breathe = 0.64 + 0.36 * (0.5 + 0.5 * sin(time * 2.1 + phase))
                let bulbCenter = CGPoint(x: pt.x, y: pt.y + 6.8)

                // Prominent warm luminous halo
                let haloR = (isLightMode ? 13.5 : 18.0) + 4.0 * breathe
                let haloRect = CGRect(x: bulbCenter.x - haloR, y: bulbCenter.y - haloR, width: haloR * 2, height: haloR * 2)
                context.fill(
                    Path(ellipseIn: haloRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            c.main.opacity((isLightMode ? 0.46 : 0.66) * breathe),
                            c.main.opacity((isLightMode ? 0.15 : 0.24) * breathe),
                            c.main.opacity(0.0)
                        ]),
                        center: bulbCenter,
                        startRadius: 1.8,
                        endRadius: haloR
                    )
                )

                // Crisp dark brass/green socket cap
                context.fill(
                    Path(roundedRect: CGRect(x: pt.x - 2.6, y: pt.y - 0.8, width: 5.2, height: 3.6), cornerRadius: 1.0),
                    with: .color(Color(red: 0.11, green: 0.22, blue: 0.14))
                )

                // Plump classic C9 teardrop Christmas glass bulb (~8.6 x 12.2 pt)
                var bulb = Path()
                bulb.move(to: CGPoint(x: pt.x - 2.4, y: pt.y + 2.4))
                bulb.addCurve(
                    to: CGPoint(x: pt.x, y: pt.y + 13.0),
                    control1: CGPoint(x: pt.x - 5.6, y: pt.y + 6.8),
                    control2: CGPoint(x: pt.x - 3.6, y: pt.y + 12.3)
                )
                bulb.addCurve(
                    to: CGPoint(x: pt.x + 2.4, y: pt.y + 2.4),
                    control1: CGPoint(x: pt.x + 3.6, y: pt.y + 12.3),
                    control2: CGPoint(x: pt.x + 5.6, y: pt.y + 6.8)
                )
                bulb.closeSubpath()

                context.fill(
                    bulb,
                    with: .radialGradient(
                        Gradient(colors: [c.core, c.main, c.rim]),
                        center: CGPoint(x: bulbCenter.x - 0.8, y: bulbCenter.y - 0.6),
                        startRadius: 0.6,
                        endRadius: 6.4
                    )
                )
                context.stroke(
                    bulb,
                    with: .color(c.rim.opacity(isLightMode ? 0.72 : 0.42)),
                    lineWidth: isLightMode ? 0.85 : 0.6
                )

                // Bright incandescent filament core + curved glass specular reflection
                context.fill(
                    Path(ellipseIn: CGRect(x: bulbCenter.x - 1.7, y: bulbCenter.y - 1.5, width: 3.4, height: 4.0)),
                    with: .color(Color.white.opacity(0.66 + 0.32 * breathe))
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: bulbCenter.x - 2.6, y: bulbCenter.y - 2.4, width: 1.4, height: 2.8)),
                    with: .color(Color.white.opacity(0.68))
                )

                globalIdx += 1
            }
        }
    }

    private func drawCrimsonBowAndHolly(
        context: inout GraphicsContext,
        center: CGPoint,
        scale: Double
    ) {
        let leafCol = ChristmasPalette.pineGreen
        let ribbonDark = ChristmasPalette.lightDeepCrimson
        let ribbonBright = ChristmasPalette.vintageCrimson
        let berryRed = Color(red: 0.96, green: 0.16, blue: 0.24)

        for side in [-1.0, 1.0] {
            var leaf = Path()
            let tip = CGPoint(x: center.x + side * 11.2 * scale, y: center.y + 3.4 * scale)
            leaf.move(to: center)
            leaf.addQuadCurve(to: tip, control: CGPoint(x: center.x + side * 5.6 * scale, y: center.y - 3.0 * scale))
            leaf.addQuadCurve(to: center, control: CGPoint(x: center.x + side * 5.0 * scale, y: center.y + 5.6 * scale))
            leaf.closeSubpath()
            context.fill(leaf, with: .color(leafCol))
        }

        for side in [-1.0, 1.0] {
            var tail = Path()
            tail.move(to: CGPoint(x: center.x + side * 1.0 * scale, y: center.y + 1.2 * scale))
            tail.addLine(to: CGPoint(x: center.x + side * 5.5 * scale, y: center.y + 9.6 * scale))
            tail.addLine(to: CGPoint(x: center.x + side * 2.6 * scale, y: center.y + 8.4 * scale))
            tail.addLine(to: CGPoint(x: center.x + side * 0.8 * scale, y: center.y + 10.0 * scale))
            tail.closeSubpath()
            context.fill(tail, with: .color(ribbonDark))
        }

        for side in [-1.0, 1.0] {
            var loop = Path()
            loop.move(to: center)
            loop.addCurve(
                to: center,
                control1: CGPoint(x: center.x + side * 9.0 * scale, y: center.y - 5.5 * scale),
                control2: CGPoint(x: center.x + side * 8.2 * scale, y: center.y + 5.2 * scale)
            )
            context.fill(loop, with: .color(ribbonBright))
        }

        let berries: [(Double, Double)] = [(-2.2, 1.8), (2.2, 1.8), (0.0, 3.6)]
        for (dx, dy) in berries {
            let bx = center.x + dx * scale
            let by = center.y + dy * scale
            let br = 1.85 * scale
            context.fill(Path(ellipseIn: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)), with: .color(berryRed))
            context.fill(Path(ellipseIn: CGRect(x: bx - br * 0.4, y: by - br * 0.5, width: br * 0.6, height: br * 0.6)), with: .color(Color.white.opacity(0.80)))
        }
    }

    private func drawMiniTopPineWreath(context: inout GraphicsContext, center: CGPoint) {
        let r = 9.5
        let ring = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))

        context.stroke(ring, with: .color(ChristmasPalette.pineGreen), style: StrokeStyle(lineWidth: 5.4))
        context.stroke(
            ring,
            with: .color(Color(red: 0.20, green: 0.58, blue: 0.35)),
            style: StrokeStyle(lineWidth: 2.8, lineCap: .round, dash: [2.8, 2.2])
        )

        for i in 0..<6 {
            let a = Double(i) * (.pi / 3.0) + 0.52
            let px = center.x + cos(a) * r
            let py = center.y + sin(a) * r
            let col = (i % 2 == 0) ? Color(red: 1.0, green: 0.78, blue: 0.22) : Color(red: 0.96, green: 0.18, blue: 0.25)
            context.fill(Path(ellipseIn: CGRect(x: px - 1.75, y: py - 1.75, width: 3.5, height: 3.5)), with: .color(col))
        }

        drawCrimsonBowAndHolly(context: &context, center: CGPoint(x: center.x, y: center.y - r + 0.5), scale: 0.84)
    }
}
#endif
