#if DONBY_CHRISTMAS_MODULE
import SwiftUI
import DonbyCore

// MARK: - Solid Pure-White Bottom Window Snow Ridge & Hero Poster Top Snow Blanket

/// Clean, solid pure-white (`#FFFFFF`, zero translucency layering) undulating snow ridge along the
/// bottom edge of the window, keeping sidebar settings and bottom content 100% unobstructed.
struct ChristmasSnowAccumulationView: View {
    let time: TimeInterval
    let buildup: Double
    let isLightMode: Bool
    let showTopGarland: Bool

    var body: some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { context, size in
            guard size.width > 120, size.height > 120, buildup > 0.05 else { return }
            drawPureWhiteBottomSnowRidge(context: &context, size: size)
        }
        .allowsHitTesting(false)
    }

    private func buildRidgePath(
        width: Double,
        height: Double,
        baseDepth: Double,
        amp: Double,
        phase: Double
    ) -> Path {
        var path = Path()
        let samples = 52
        path.move(to: CGPoint(x: 0, y: height))

        for i in 0...samples {
            let t = Double(i) / Double(samples)
            let x = t * width
            let wave1 = sin(t * .pi * 5.2 + phase) * amp
            let wave2 = cos(t * .pi * 2.6 - phase * 0.7) * (amp * 0.55)
            let y = height - max(3.0, baseDepth + wave1 + wave2)
            path.addLine(to: CGPoint(x: x, y: y))
        }

        path.addLine(to: CGPoint(x: width, y: height))
        path.closeSubpath()
        return path
    }

    private func drawPureWhiteBottomSnowRidge(context: inout GraphicsContext, size: CGSize) {
        let ridge = buildRidgePath(
            width: size.width,
            height: size.height,
            baseDepth: 9.2 * buildup,
            amp: 3.2 * buildup,
            phase: 2.2
        )

        // Subtle crisp contour only on Light Mode so pure white separates cleanly from light canvas
        if isLightMode {
            context.stroke(
                ridge,
                with: .color(Color(red: 0.78, green: 0.81, blue: 0.86)),
                lineWidth: 0.9
            )
        }

        // 100% solid pure white snow — zero transparency layers
        context.fill(ridge, with: .color(Color.white))
    }
}

// MARK: - Home Hero Carousel Pure-White Top Snow Cap

/// Solid pure-white (`#FFFFFF`, zero translucency layering) sculpted snow blanket resting along the
/// top edge of the big Home Hero Poster. Clips cleanly to the hero's rounded corners and scrolls
/// natively at 120Hz with the poster.
struct ChristmasHeroSnowCapView: View {
    @ObservedObject private var manager = ChristmasModuleManager.shared
    let cornerRadius: CGFloat

    var body: some View {
        if manager.isEnabled && manager.snowAccumulationEnabled {
            TimelineView(.animation(minimumInterval: 0.25, paused: manager.isAppHidden || isFullyBuilt)) { timeline in
                let buildup = manager.snowBuildupFraction(at: timeline.date)
                Canvas(opaque: false, colorMode: .linear) { context, size in
                    guard size.width > 120, buildup > 0.05 else { return }
                    drawPureWhiteHeroSnow(context: &context, size: size, buildup: buildup)
                }
            }
            .frame(height: 24)
            .allowsHitTesting(false)
        }
    }

    private var isFullyBuilt: Bool {
        Date().timeIntervalSince(manager.snowAccumulationStartDate) > 30.0
    }

    private func drawPureWhiteHeroSnow(context: inout GraphicsContext, size: CGSize, buildup: Double) {
        let w = size.width
        let samples = 60
        let baseDepth = 7.4 * buildup
        let cornerBoost = 5.6 * buildup
        let amp = 2.4 * buildup

        var snow = Path()
        snow.move(to: CGPoint(x: 0, y: 0))
        snow.addLine(to: CGPoint(x: w, y: 0))

        for i in stride(from: samples, through: 0, by: -1) {
            let t = Double(i) / Double(samples)
            let x = t * w
            let cornerFactor = pow(abs(t * 2.0 - 1.0), 2.1)
            let w1 = sin(t * .pi * 7.2 + 0.9) * amp
            let w2 = cos(t * .pi * 13.0 - 0.5) * (amp * 0.42)
            let y = max(2.8, baseDepth + cornerBoost * cornerFactor + w1 + w2)
            snow.addLine(to: CGPoint(x: x, y: y))
        }

        snow.closeSubpath()

        // 100% solid opaque pure white snow resting cleanly along the top of the movie hero poster
        context.fill(snow, with: .color(Color.white))
    }
}
#endif
