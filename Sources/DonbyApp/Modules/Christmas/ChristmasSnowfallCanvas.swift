#if DONBY_CHRISTMAS_MODULE
import SwiftUI
import DonbyCore

// MARK: - Single-Layer Gentle Snowfall Engine (Round Snow Dots + Flaky Snowflakes)

/// Pre-allocated deterministic snowflake seed (single uniform layer, zero per-frame allocations).
struct SnowflakeSeed {
    enum ShapeKind {
        case roundDot
        case petalFlake    // Soft organic tumbling flat snowflake
        case crystalFlake  // Delicate 6-arm crystalline snowflake
    }

    let kind: ShapeKind
    let baseX: Double      // Normalized [0, 1] initial X
    let baseY: Double      // Normalized [0, 1] initial Y
    let radius: Double     // 1.15...2.7pt dots, 3.2...5.2pt flaky snowflakes
    let speedY: Double     // 24...74 pt/sec calm Stitch cadence
    let speedX: Double     // -14...+14 pt/sec gentle drift
    let opacity: Double    // 0.42...0.90
    let rotOffset: Double  // Initial rotation (rad)
    let rotSpeed: Double   // Gentle spin (rad/s)
    let tumbleFreq: Double // Soft 3D flutter cadence for flaky snow
    let phase: Double      // Phase offset
}

struct FestiveBurstSeed {
    let angle: Double
    let speed: Double
    let radius: Double
    let colorIndex: Int
    let spin: Double
    let isStar: Bool
}

struct SnowSweepSeed {
    let startXFrac: Double
    let launchSpeedY: Double
    let driftX: Double
    let swirlFreq: Double
    let swirlAmp: Double
    let radius: Double
    let phase: Double
}

private enum ChristmasParticleCatalog {
    static let maxFlakes = 92

    private static func nextUnit(_ state: inout UInt64) -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let shifted = (state >> 11) & ((1 << 53) - 1)
        return Double(shifted) / Double(1 << 53)
    }

    static let snowflakes: [SnowflakeSeed] = {
        var rng: UInt64 = 0x2026_1224_5717_C401
        var items: [SnowflakeSeed] = []
        items.reserveCapacity(maxFlakes)

        for i in 0..<maxFlakes {
            // Single uniform layer: ~70% calm round snow dots + ~30% delicate flaky snowflakes
            let kind: SnowflakeSeed.ShapeKind
            switch i % 10 {
            case 2, 7:
                kind = .petalFlake
            case 5:
                kind = .crystalFlake
            default:
                kind = .roundDot
            }

            let radius: Double
            let opacity: Double
            switch kind {
            case .roundDot:
                radius = 1.15 + nextUnit(&rng) * 1.55
                opacity = 0.40 + nextUnit(&rng) * 0.46
            case .petalFlake:
                radius = 3.2 + nextUnit(&rng) * 1.65
                opacity = 0.58 + nextUnit(&rng) * 0.34
            case .crystalFlake:
                radius = 3.9 + nextUnit(&rng) * 1.75
                opacity = 0.64 + nextUnit(&rng) * 0.30
            }

            // Same unified gentle falling cadence across all flakes (24...74 pt/sec, zero layer separation)
            let speedY = 24.0 + nextUnit(&rng) * 50.0
            let speedX = -14.0 + nextUnit(&rng) * 28.0
            let rotOffset = nextUnit(&rng) * .pi * 2.0
            let rotSpeed = (nextUnit(&rng) > 0.5 ? 1.0 : -1.0) * (0.35 + nextUnit(&rng) * 0.60)
            let tumbleFreq = 0.9 + nextUnit(&rng) * 1.1
            let phase = nextUnit(&rng) * .pi * 2.0

            items.append(
                SnowflakeSeed(
                    kind: kind,
                    baseX: nextUnit(&rng),
                    baseY: nextUnit(&rng),
                    radius: radius,
                    speedY: speedY,
                    speedX: speedX,
                    opacity: opacity,
                    rotOffset: rotOffset,
                    rotSpeed: rotSpeed,
                    tumbleFreq: tumbleFreq,
                    phase: phase
                )
            )
        }
        return items
    }()

    static let magicBurstSeeds: [FestiveBurstSeed] = {
        var rng: UInt64 = 0x5A17_A01E_9876_5432
        return (0..<26).map { i in
            FestiveBurstSeed(
                angle: -Double.pi * 0.14 - nextUnit(&rng) * Double.pi * 0.62,
                speed: 65.0 + nextUnit(&rng) * 140.0,
                radius: 1.8 + nextUnit(&rng) * 2.4,
                colorIndex: i % 4,
                spin: (nextUnit(&rng) - 0.5) * 4.5,
                isStar: i % 2 == 0
            )
        }
    }()

    static let snowSweepSeeds: [SnowSweepSeed] = {
        var rng: UInt64 = 0x50F7_540E_1224_ABCD
        return (0..<34).map { _ in
            SnowSweepSeed(
                startXFrac: 0.04 + nextUnit(&rng) * 0.92,
                launchSpeedY: 75.0 + nextUnit(&rng) * 120.0,
                driftX: (nextUnit(&rng) - 0.40) * 95.0,
                swirlFreq: 1.8 + nextUnit(&rng) * 2.6,
                swirlAmp: 8.0 + nextUnit(&rng) * 14.0,
                radius: 1.4 + nextUnit(&rng) * 2.0,
                phase: nextUnit(&rng) * .pi * 2.0
            )
        }
    }()
}

// MARK: - SwiftUI Single-Layer Snowfall Canvas

struct ChristmasSnowfallCanvas: View {
    let time: TimeInterval
    let intensity: ChristmasSnowIntensity
    let isLightMode: Bool
    let showSteadySnow: Bool
    let lastSnowSweepDate: Date?
    let lastMagicBurstDate: Date?
    let nowDate: Date

    var body: some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { context, size in
            guard size.width > 10, size.height > 10 else { return }

            if showSteadySnow {
                drawUniformSnowfall(context: &context, size: size)
            }

            if let sweepDate = lastSnowSweepDate {
                let age = nowDate.timeIntervalSince(sweepDate)
                if age >= 0 && age < 2.0 {
                    drawSnowSweepFlurry(context: &context, size: size, age: age)
                }
            }

            if let burstDate = lastMagicBurstDate {
                let age = nowDate.timeIntervalSince(burstDate)
                if age >= 0 && age < 1.9 {
                    drawMagicSparkles(context: &context, size: size, age: age)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func drawUniformSnowfall(context: inout GraphicsContext, size: CGSize) {
        let count = min(intensity.flakeCount, ChristmasParticleCatalog.snowflakes.count)
        let speedScale = intensity.speedMultiplier
        let wrapW = size.width + 16.0
        let wrapH = size.height + 16.0

        for idx in 0..<count {
            let f = ChristmasParticleCatalog.snowflakes[idx]
            let rawY = f.baseY * wrapH + time * f.speedY * speedScale
            let y = rawY.truncatingRemainder(dividingBy: wrapH) - 8.0

            let rawX = f.baseX * wrapW + time * f.speedX * speedScale
            var x = rawX.truncatingRemainder(dividingBy: wrapW)
            if x < 0 { x += wrapW }
            x -= 8.0

            guard x > -10, x < size.width + 10, y > -10, y < size.height + 10 else { continue }

            let edgeFade: Double
            if y < 18 {
                edgeFade = max(0, y / 18.0)
            } else if y > size.height - 14 {
                edgeFade = max(0, (size.height - y) / 14.0)
            } else {
                edgeFade = 1.0
            }

            let alpha = f.opacity * edgeFade
            guard alpha > 0.03 else { continue }

            let center = CGPoint(x: x, y: y)
            switch f.kind {
            case .roundDot:
                drawSnowDot(context: &context, center: center, radius: f.radius, alpha: alpha)
            case .petalFlake:
                drawTumblingPetalFlake(
                    context: &context,
                    center: center,
                    radius: f.radius,
                    rotation: f.rotOffset + time * f.rotSpeed,
                    tumbleScaleY: 0.62 + 0.38 * abs(cos(time * f.tumbleFreq + f.phase)),
                    alpha: alpha
                )
            case .crystalFlake:
                drawDelicateCrystalFlake(
                    context: &context,
                    center: center,
                    radius: f.radius,
                    rotation: f.rotOffset + time * f.rotSpeed,
                    alpha: alpha
                )
            }
        }
    }

    private func drawSnowDot(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: Double,
        alpha: Double
    ) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        if isLightMode {
            let rimRect = rect.insetBy(dx: -0.6, dy: -0.6)
            context.fill(
                Path(ellipseIn: rimRect),
                with: .color(Color(red: 0.48, green: 0.54, blue: 0.62).opacity(alpha * 0.34))
            )
            context.fill(
                Path(ellipseIn: rect),
                with: .color(Color.white.opacity(min(1.0, alpha * 1.08)))
            )
        } else {
            context.fill(
                Path(ellipseIn: rect),
                with: .color(ChristmasPalette.warmSnow.opacity(alpha))
            )
        }
    }

    /// Flat organic scalloped snowflake petal gently fluttering in 3D as it falls.
    private func drawTumblingPetalFlake(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: Double,
        rotation: Double,
        tumbleScaleY: Double,
        alpha: Double
    ) {
        var ctx = context
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: Angle(radians: rotation))
        ctx.scaleBy(x: 1.0, y: tumbleScaleY)

        var flake = Path()
        let lobes = 6
        let steps = 18
        for s in 0...steps {
            let a = Double(s) / Double(steps) * .pi * 2.0
            let wave = 0.72 + 0.28 * cos(a * Double(lobes))
            let r = radius * wave
            let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if s == 0 { flake.move(to: pt) } else { flake.addLine(to: pt) }
        }
        flake.closeSubpath()

        if isLightMode {
            ctx.stroke(
                flake,
                with: .color(Color(red: 0.45, green: 0.53, blue: 0.63).opacity(alpha * 0.42)),
                lineWidth: 0.9
            )
            ctx.fill(flake, with: .color(Color.white.opacity(min(1.0, alpha * 1.05))))
        } else {
            ctx.fill(flake, with: .color(ChristmasPalette.warmSnow.opacity(alpha * 0.92)))
        }
    }

    /// Crisp dainty 6-armed dendritic snow crystal flake.
    private func drawDelicateCrystalFlake(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: Double,
        rotation: Double,
        alpha: Double
    ) {
        var path = Path()
        let branchPos = radius * 0.54
        let branchLen = radius * 0.34
        let chevron: Double = 0.60

        for i in 0..<6 {
            let a = rotation + Double(i) * (.pi / 3.0)
            let ca = cos(a)
            let sa = sin(a)
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + ca * radius, y: center.y + sa * radius))

            let p1 = CGPoint(x: center.x + ca * branchPos, y: center.y + sa * branchPos)
            path.move(to: p1)
            path.addLine(to: CGPoint(x: p1.x + cos(a + chevron) * branchLen, y: p1.y + sin(a + chevron) * branchLen))
            path.move(to: p1)
            path.addLine(to: CGPoint(x: p1.x + cos(a - chevron) * branchLen, y: p1.y + sin(a - chevron) * branchLen))
        }

        let lw = max(0.85, radius * 0.16)
        if isLightMode {
            context.stroke(
                path,
                with: .color(Color(red: 0.45, green: 0.55, blue: 0.68).opacity(alpha * 0.50)),
                style: StrokeStyle(lineWidth: lw + 0.9, lineCap: .round)
            )
            context.stroke(
                path,
                with: .color(Color.white.opacity(min(1.0, alpha * 1.05))),
                style: StrokeStyle(lineWidth: lw, lineCap: .round)
            )
        } else {
            context.stroke(
                path,
                with: .color(ChristmasPalette.warmSnow.opacity(alpha * 0.94)),
                style: StrokeStyle(lineWidth: lw, lineCap: .round)
            )
        }
    }

    private func drawSnowSweepFlurry(context: inout GraphicsContext, size: CGSize, age: TimeInterval) {
        let progress = age / 2.0
        let fade = (1.0 - progress) * (1.0 - progress)
        let gravity = 96.0

        for s in ChristmasParticleCatalog.snowSweepSeeds {
            let startX = s.startXFrac * size.width
            let startY = size.height - 8.0
            let y = startY - (s.launchSpeedY * age) + 0.5 * gravity * age * age
            let x = startX + s.driftX * age + sin(age * s.swirlFreq + s.phase) * s.swirlAmp
            let r = s.radius * (1.0 - progress * 0.4)
            guard r > 0.4 else { continue }
            drawSnowDot(context: &context, center: CGPoint(x: x, y: y), radius: r, alpha: fade * 0.85)
        }
    }

    private func drawMagicSparkles(context: inout GraphicsContext, size: CGSize, age: TimeInterval) {
        let progress = age / 1.9
        let fade = pow(max(0, 1.0 - progress), 1.5)
        let origin = CGPoint(x: min(102, size.width * 0.14), y: size.height - 96)

        let colors: [Color] = [
            ChristmasPalette.goldStar,
            ChristmasPalette.vintageCrimson,
            ChristmasPalette.festiveGreen,
            ChristmasPalette.warmSnow
        ]

        for p in ChristmasParticleCatalog.magicBurstSeeds {
            let drag = 1.0 - exp(-age * 2.2)
            let dist = p.speed * drag * 0.88
            let x = origin.x + cos(p.angle) * dist
            let y = origin.y + sin(p.angle) * dist + 38.0 * age * age
            let color = colors[p.colorIndex].opacity(fade * 0.92)
            let r = p.radius * (0.7 + 0.3 * (1.0 - progress))

            if p.isStar {
                var path = Path()
                let inner = r * 0.34
                let outer = r * 1.4
                for i in 0..<8 {
                    let a = p.spin * age + Double(i) * (.pi / 4.0)
                    let rad = (i % 2 == 0) ? outer : inner
                    let pt = CGPoint(x: x + cos(a) * rad, y: y + sin(a) * rad)
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                path.closeSubpath()
                context.fill(path, with: .color(color))
            } else {
                context.fill(
                    Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                    with: .color(color)
                )
            }
        }
    }
}
#endif
