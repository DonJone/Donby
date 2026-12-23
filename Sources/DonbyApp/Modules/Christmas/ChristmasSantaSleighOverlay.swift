#if DONBY_CHRISTMAS_MODULE
import SwiftUI

// MARK: - Santa's Sleigh & Leaping Reindeer Flyby Easter Egg

struct ChristmasSantaSleighOverlay: View {
    let nowDate: Date
    let startDate: Date
    let isLightMode: Bool

    private var duration: TimeInterval { ChristmasModuleManager.sleighFlybyDuration }

    var body: some View {
        let elapsed = nowDate.timeIntervalSince(startDate)
        if elapsed >= 0 && elapsed <= duration {
            Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { context, size in
                guard size.width > 200, size.height > 140 else { return }
                let progress = elapsed / duration
                drawFlyby(context: &context, size: size, progress: progress, elapsed: elapsed)
            }
            .allowsHitTesting(false)
        }
    }

    private func trajectoryPoint(t: Double, size: CGSize) -> CGPoint {
        let x = -210.0 + t * (size.width + 420.0)
        // Graceful moonlit upward-sweeping parabolic arc across upper sky
        let baseArcY = size.height * (0.29 - 0.13 * sin(t * .pi))
        let gentleBob = sin(t * .pi * 5.0) * 6.5
        return CGPoint(x: x, y: max(48.0, baseArcY + gentleBob))
    }

    private func drawFlyby(
        context: inout GraphicsContext,
        size: CGSize,
        progress: Double,
        elapsed: TimeInterval
    ) {
        let headPos = trajectoryPoint(t: progress, size: size)
        let aheadPos = trajectoryPoint(t: min(1.0, progress + 0.01), size: size)
        let pitchAngle = atan2(aheadPos.y - headPos.y, max(1.0, aheadPos.x - headPos.x))

        // Smooth edge fade-in / fade-out
        let envelope: Double
        if progress < 0.08 {
            envelope = progress / 0.08
        } else if progress > 0.90 {
            envelope = (1.0 - progress) / 0.10
        } else {
            envelope = 1.0
        }

        // 1. Shimmering golden stardust trail behind the sleigh
        drawStardustTrail(context: &context, size: size, progress: progress, elapsed: elapsed, envelope: envelope)

        // 2. Transform into sleigh local frame (origin at sleigh center, flying left-to-right)
        var localCtx = context
        localCtx.opacity = envelope
        localCtx.translateBy(x: headPos.x, y: headPos.y)
        localCtx.rotate(by: Angle(radians: pitchAngle))

        let silhouetteFill = isLightMode
            ? ChristmasPalette.lightEspressoInk.opacity(0.88)
            : ChristmasPalette.warmSnow.opacity(0.92)
        let crimsonAccent = ChristmasPalette.vintageCrimson
        let goldAccent = isLightMode
            ? ChristmasPalette.goldStar
            : ChristmasPalette.warmPeach

        // 3. Reindeer team (4 bounding deer ahead of the sleigh; index 3 is lead Rudolph)
        let deerXOffsets: [Double] = [34, 62, 90, 118]
        var harnessPath = Path()
        harnessPath.move(to: CGPoint(x: 8, y: -4))

        for (idx, dx) in deerXOffsets.enumerated() {
            let phase = elapsed * 10.5 - Double(idx) * 1.15
            let leapY = sin(phase) * 3.4 - Double(idx) * 1.1
            let deerOrigin = CGPoint(x: dx, y: leapY)
            harnessPath.addLine(to: CGPoint(x: deerOrigin.x - 4, y: deerOrigin.y - 3))
            drawReindeer(
                context: &localCtx,
                origin: deerOrigin,
                stridePhase: phase,
                bodyColor: silhouetteFill,
                goldColor: goldAccent,
                isRudolph: idx == deerXOffsets.count - 1,
                elapsed: elapsed
            )
        }

        // Golden reins connecting sleigh to reindeer team
        localCtx.stroke(
            harnessPath,
            with: .color(goldAccent.opacity(0.82)),
            style: StrokeStyle(lineWidth: 1.05, lineCap: .round, lineJoin: .round)
        )

        // 4. Santa's ornate sleigh with gift sack and Santa hat
        drawSantaAndSleigh(
            context: &localCtx,
            bodyColor: silhouetteFill,
            crimson: crimsonAccent,
            gold: goldAccent
        )
    }

    private func drawStardustTrail(
        context: inout GraphicsContext,
        size: CGSize,
        progress: Double,
        elapsed: TimeInterval,
        envelope: Double
    ) {
        let count = 34
        for i in 0..<count {
            let lag = Double(i) * 0.0085
            let sampleT = progress - lag
            guard sampleT > 0 else { continue }
            let pt = trajectoryPoint(t: sampleT, size: size)
            let ageRatio = Double(i) / Double(count)
            let fade = pow(1.0 - ageRatio, 1.65) * envelope
            let scatterY = sin(Double(i) * 2.7 + elapsed * 3.2) * (4.0 + ageRatio * 14.0)
            let scatterX = cos(Double(i) * 1.9) * (3.0 + ageRatio * 8.0) - 22.0
            let pos = CGPoint(x: pt.x + scatterX, y: pt.y + scatterY + ageRatio * 9.0)

            let color = (i % 3 == 0)
                ? Color(red: 1.0, green: 0.90, blue: 0.50).opacity(fade * (isLightMode ? 0.85 : 0.92))
                : (i % 3 == 1
                    ? Color(red: 1.0, green: 0.72, blue: 0.28).opacity(fade * 0.78)
                    : Color(red: 0.76, green: 0.92, blue: 1.0).opacity(fade * (isLightMode ? 0.65 : 0.80)))

            if i % 2 == 0 {
                let r = (3.4 - ageRatio * 1.9) * (0.75 + 0.25 * sin(elapsed * 8.0 + Double(i)))
                var star = Path()
                star.move(to: CGPoint(x: pos.x - r, y: pos.y))
                star.addLine(to: CGPoint(x: pos.x + r, y: pos.y))
                star.move(to: CGPoint(x: pos.x, y: pos.y - r))
                star.addLine(to: CGPoint(x: pos.x, y: pos.y + r))
                context.stroke(star, with: .color(color), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            } else {
                let r = max(0.7, 2.1 - ageRatio * 1.3)
                context.fill(
                    Path(ellipseIn: CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2)),
                    with: .color(color)
                )
            }
        }
    }

    private func drawSantaAndSleigh(
        context: inout GraphicsContext,
        bodyColor: Color,
        crimson: Color,
        gold: Color
    ) {
        // Ornate curved gold sleigh runner
        var runner = Path()
        runner.move(to: CGPoint(x: -28, y: 10))
        runner.addLine(to: CGPoint(x: 11, y: 10))
        runner.addCurve(
            to: CGPoint(x: 20, y: 2),
            control1: CGPoint(x: 17, y: 10),
            control2: CGPoint(x: 22, y: 6)
        )
        runner.addCurve(
            to: CGPoint(x: 14, y: 1),
            control1: CGPoint(x: 19, y: -1),
            control2: CGPoint(x: 15, y: 0)
        )
        context.stroke(runner, with: .color(gold), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

        // Vertical runner struts
        var struts = Path()
        struts.move(to: CGPoint(x: -16, y: 10))
        struts.addLine(to: CGPoint(x: -14, y: 4))
        struts.move(to: CGPoint(x: 2, y: 10))
        struts.addLine(to: CGPoint(x: 4, y: 4))
        context.stroke(struts, with: .color(gold), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

        // Overflowing gift sack behind Santa
        context.fill(
            Path(ellipseIn: CGRect(x: -24, y: -13, width: 15, height: 13)),
            with: .color(Color(red: 0.72, green: 0.48, blue: 0.24).opacity(0.95))
        )
        // Tiny peeking emerald & gold gifts in sack
        context.fill(
            Path(roundedRect: CGRect(x: -21, y: -16, width: 5.5, height: 5.5), cornerRadius: 1),
            with: .color(Color(red: 0.16, green: 0.72, blue: 0.42))
        )
        context.fill(
            Path(roundedRect: CGRect(x: -15, y: -15, width: 5.0, height: 5.0), cornerRadius: 1),
            with: .color(gold)
        )

        // Santa torso & head silhouette
        context.fill(
            Path(ellipseIn: CGRect(x: -9, y: -11, width: 11, height: 11)),
            with: .color(crimson)
        )
        context.fill(
            Path(ellipseIn: CGRect(x: -5.5, y: -16.5, width: 6.5, height: 6.5)),
            with: .color(bodyColor)
        )
        // Flowing crimson Santa hat + white pom-pom
        var hat = Path()
        hat.move(to: CGPoint(x: -6, y: -15))
        hat.addLine(to: CGPoint(x: 1, y: -15))
        hat.addQuadCurve(to: CGPoint(x: -12, y: -20), control: CGPoint(x: -4, y: -23))
        hat.closeSubpath()
        context.fill(hat, with: .color(crimson))
        context.fill(
            Path(ellipseIn: CGRect(x: -14.2, y: -21.8, width: 3.6, height: 3.6)),
            with: .color(Color.white)
        )

        // Crimson sculpted sleigh hull
        var hull = Path()
        hull.move(to: CGPoint(x: -26, y: -5))
        hull.addCurve(
            to: CGPoint(x: -18, y: 5),
            control1: CGPoint(x: -28, y: 1),
            control2: CGPoint(x: -23, y: 5)
        )
        hull.addLine(to: CGPoint(x: 8, y: 5))
        hull.addCurve(
            to: CGPoint(x: 15, y: -4),
            control1: CGPoint(x: 13, y: 5),
            control2: CGPoint(x: 16, y: 0)
        )
        hull.addCurve(
            to: CGPoint(x: 4, y: -1),
            control1: CGPoint(x: 12, y: -5),
            control2: CGPoint(x: 8, y: -1)
        )
        hull.addLine(to: CGPoint(x: -14, y: -1))
        hull.addCurve(
            to: CGPoint(x: -26, y: -5),
            control1: CGPoint(x: -20, y: -1),
            control2: CGPoint(x: -23, y: -7)
        )
        hull.closeSubpath()
        context.fill(hull, with: .color(crimson))
        context.stroke(hull, with: .color(gold.opacity(0.9)), lineWidth: 1.0)
    }

    private func drawReindeer(
        context: inout GraphicsContext,
        origin: CGPoint,
        stridePhase: Double,
        bodyColor: Color,
        goldColor: Color,
        isRudolph: Bool,
        elapsed: TimeInterval
    ) {
        let ox = origin.x
        let oy = origin.y
        let frontKick = sin(stridePhase) * 5.2
        let backKick = sin(stridePhase + .pi * 0.85) * 5.2

        // Torso
        context.fill(
            Path(ellipseIn: CGRect(x: ox - 8.5, y: oy - 4.2, width: 14.5, height: 6.2)),
            with: .color(bodyColor)
        )

        // Lifted neck & head
        var headNeck = Path()
        headNeck.move(to: CGPoint(x: ox + 3.0, y: oy - 2.5))
        headNeck.addLine(to: CGPoint(x: ox + 7.2, y: oy - 8.8))
        headNeck.addLine(to: CGPoint(x: ox + 12.2, y: oy - 7.8))
        headNeck.addLine(to: CGPoint(x: ox + 11.4, y: oy - 5.4))
        headNeck.addLine(to: CGPoint(x: ox + 5.8, y: oy - 0.5))
        headNeck.closeSubpath()
        context.fill(headNeck, with: .color(bodyColor))

        // Tiny lifted tail
        var tail = Path()
        tail.move(to: CGPoint(x: ox - 8.0, y: oy - 2.2))
        tail.addLine(to: CGPoint(x: ox - 11.2, y: oy - 4.5))
        context.stroke(tail, with: .color(bodyColor), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

        // Branching antlers
        var antlers = Path()
        let brow = CGPoint(x: ox + 7.6, y: oy - 8.8)
        antlers.move(to: brow)
        antlers.addLine(to: CGPoint(x: brow.x - 1.5, y: brow.y - 5.5))
        antlers.move(to: CGPoint(x: brow.x - 0.8, y: brow.y - 2.8))
        antlers.addLine(to: CGPoint(x: brow.x + 1.8, y: brow.y - 5.2))
        antlers.move(to: CGPoint(x: brow.x - 1.1, y: brow.y - 4.0))
        antlers.addLine(to: CGPoint(x: brow.x - 3.6, y: brow.y - 5.6))
        context.stroke(antlers, with: .color(goldColor.opacity(0.92)), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))

        // Animated leaping legs
        var legs = Path()
        // Forelegs
        legs.move(to: CGPoint(x: ox + 3.6, y: oy + 0.5))
        legs.addLine(to: CGPoint(x: ox + 6.5 + frontKick * 0.65, y: oy + 6.8 - frontKick * 0.25))
        legs.move(to: CGPoint(x: ox + 2.2, y: oy + 0.8))
        legs.addLine(to: CGPoint(x: ox + 4.2 - frontKick * 0.45, y: oy + 7.2))
        // Hindlegs
        legs.move(to: CGPoint(x: ox - 5.6, y: oy + 0.6))
        legs.addLine(to: CGPoint(x: ox - 9.2 + backKick * 0.65, y: oy + 6.8 + backKick * 0.2))
        legs.move(to: CGPoint(x: ox - 4.2, y: oy + 0.8))
        legs.addLine(to: CGPoint(x: ox - 6.8 - backKick * 0.45, y: oy + 7.2))
        context.stroke(legs, with: .color(bodyColor), style: StrokeStyle(lineWidth: 1.55, lineCap: .round))

        // Festive crimson collar on each reindeer
        var collar = Path()
        collar.move(to: CGPoint(x: ox + 3.4, y: oy - 3.6))
        collar.addLine(to: CGPoint(x: ox + 5.8, y: oy - 1.0))
        context.stroke(collar, with: .color(Color(red: 0.94, green: 0.20, blue: 0.28)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

        // Rudolph's glowing red nose!
        if isRudolph {
            let nose = CGPoint(x: ox + 12.6, y: oy - 6.8)
            let pulse = 0.72 + 0.28 * sin(elapsed * 9.0)
            let glowR = 6.5 + pulse * 3.5
            context.fill(
                Path(ellipseIn: CGRect(x: nose.x - glowR, y: nose.y - glowR, width: glowR * 2, height: glowR * 2)),
                with: .radialGradient(
                    Gradient(colors: [
                        Color(red: 1.0, green: 0.22, blue: 0.28).opacity(0.85 * pulse),
                        Color(red: 1.0, green: 0.20, blue: 0.28).opacity(0.0)
                    ]),
                    center: nose,
                    startRadius: 0.5,
                    endRadius: glowR
                )
            )
            context.fill(
                Path(ellipseIn: CGRect(x: nose.x - 1.8, y: nose.y - 1.8, width: 3.6, height: 3.6)),
                with: .color(Color(red: 1.0, green: 0.24, blue: 0.30))
            )
        }
    }
}
#endif
