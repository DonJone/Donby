#if DONBY_CHRISTMAS_MODULE
import SwiftUI
import DonbyCore

// MARK: - Unified Main Window Christmas Overlay Compositor

public struct ChristmasWindowOverlayView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = ChristmasModuleManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        if manager.isEnabled {
            let isLight = appState.isLightMode
            let hasFastMotion = manager.snowfallEnabled
                || manager.sleighFlybyStartDate != nil
                || manager.lastSnowSweepDate != nil
                || manager.lastMagicBurstDate != nil
            let hasLiveAnimation = hasFastMotion || manager.lightsAndGarlandEnabled
            let shouldPause = manager.shouldPauseAnimations || !hasLiveAnimation
            let isSnowFullyBuilt = Date().timeIntervalSince(manager.snowAccumulationStartDate) > 30.0
            let interval: TimeInterval = reduceMotion ? 0.25 : (hasFastMotion ? (1.0 / 60.0) : (1.0 / 20.0))

            ZStack {
                if manager.snowAccumulationEnabled {
                    TimelineView(.animation(minimumInterval: 0.25, paused: manager.shouldPauseAnimations || isSnowFullyBuilt)) { snowTimeline in
                        let buildup = manager.snowBuildupFraction(at: snowTimeline.date)
                        ChristmasSnowAccumulationView(
                            buildup: buildup,
                            isLightMode: isLight
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }

                if hasLiveAnimation {
                    TimelineView(.animation(minimumInterval: interval, paused: shouldPause)) { timeline in
                        let now = timeline.date
                        let time = now.timeIntervalSinceReferenceDate
                        let buildup = manager.snowBuildupFraction(at: now)

                        ZStack {
                            if manager.lightsAndGarlandEnabled {
                                ChristmasTopGarlandAndLightsView(
                                    time: time,
                                    palette: manager.lightPalette,
                                    isLightMode: isLight,
                                    snowBuildup: manager.snowAccumulationEnabled ? buildup : 0
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 56)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            }

                            if let sleighStart = manager.sleighFlybyStartDate, manager.easterEggsEnabled {
                                ChristmasSantaSleighOverlay(
                                    nowDate: now,
                                    startDate: sleighStart,
                                    isLightMode: isLight
                                )
                            }

                            if manager.snowfallEnabled || manager.lastSnowSweepDate != nil || manager.lastMagicBurstDate != nil {
                                ChristmasSnowfallCanvas(
                                    time: time,
                                    intensity: manager.snowIntensity,
                                    isLightMode: isLight,
                                    showSteadySnow: manager.snowfallEnabled,
                                    lastSnowSweepDate: manager.lastSnowSweepDate,
                                    lastMagicBurstDate: manager.lastMagicBurstDate,
                                    nowDate: now
                                )
                            }
                        }
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Stitch-Inspired Crisp Editorial Vector Illustrations

/// Crisp geometric Santa hat matching Stitch reference (`#B02D29` cone, warm cream pill brim & pom-pom).
struct SantaHatVectorView: View {
    var size: CGFloat = 24
    var isLightMode: Bool = false

    var body: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let sx = w / 48.0
            let sy = h / 48.0
            let strokeCol = isLightMode ? ChristmasPalette.lightEspressoInk : ChristmasPalette.warmSnow
            let trimFill = isLightMode ? Color.white : ChristmasPalette.warmSnow

            var cone = Path()
            cone.move(to: CGPoint(x: 10 * sx, y: 32 * sy))
            cone.addLine(to: CGPoint(x: 24 * sx, y: 8 * sy))
            cone.addLine(to: CGPoint(x: 38 * sx, y: 32 * sy))
            cone.closeSubpath()

            context.fill(cone, with: .color(ChristmasPalette.vintageCrimson))
            context.stroke(cone, with: .color(strokeCol), style: StrokeStyle(lineWidth: 1.5 * sx, lineJoin: .round))

            let brim = Path(roundedRect: CGRect(x: 7 * sx, y: 30 * sy, width: 34 * sx, height: 7 * sy), cornerRadius: 3.5 * sy)
            context.fill(brim, with: .color(trimFill))
            if isLightMode {
                context.stroke(brim, with: .color(strokeCol.opacity(0.65)), lineWidth: 1.0 * sx)
            }

            let pom = Path(ellipseIn: CGRect(x: 20 * sx, y: 4 * sy, width: 8 * sx, height: 8 * sy))
            context.fill(pom, with: .color(trimFill))
            if isLightMode {
                context.stroke(pom, with: .color(strokeCol.opacity(0.65)), lineWidth: 1.0 * sx)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Outlined evergreen Christmas Tree with snow cap, dashed garland arcs, baubles, gifts & star topper
/// faithfully modeled after Stitch's `136x176` illustration.
struct ChristmasTreeVectorView: View {
    let time: TimeInterval
    var width: CGFloat = 48
    var height: CGFloat = 62
    var isLightMode: Bool = false

    var body: some View {
        Canvas { context, canvasSize in
            let sx = canvasSize.width / 136.0
            let sy = canvasSize.height / 176.0
            let p = { (x: CGFloat, y: CGFloat) in CGPoint(x: x * sx, y: y * sy) }

            let treeStroke = isLightMode ? ChristmasPalette.lightEspressoInk : ChristmasPalette.champagneOutline
            let detailStroke = isLightMode ? ChristmasPalette.lightEspressoInk : ChristmasPalette.warmSnow
            let snowFill = isLightMode ? Color.white : ChristmasPalette.warmSnow
            let lw = max(0.85, 1.5 * sx)

            // 3 stacked evergreen pine triangles
            let layers: [(top: CGPoint, left: CGPoint, right: CGPoint)] = [
                (p(68, 80), p(18, 134), p(118, 134)),
                (p(68, 52), p(28, 98), p(108, 98)),
                (p(68, 28), p(40, 66), p(96, 66))
            ]
            for layer in layers {
                var tri = Path()
                tri.move(to: layer.top)
                tri.addLine(to: layer.left)
                tri.addLine(to: layer.right)
                tri.closeSubpath()
                context.fill(tri, with: .color(ChristmasPalette.pineGreen))
                context.stroke(tri, with: .color(treeStroke), style: StrokeStyle(lineWidth: lw, lineJoin: .round))
            }

            // Crisp scalloped snow cap resting on top bough
            var cap = Path()
            cap.move(to: p(54, 47))
            cap.addLine(to: p(68, 28))
            cap.addLine(to: p(82, 47))
            cap.addCurve(to: p(68, 46), control1: p(77, 44), control2: p(72, 49))
            cap.addCurve(to: p(54, 47), control1: p(64, 49), control2: p(59, 44))
            cap.closeSubpath()
            context.fill(cap, with: .color(snowFill.opacity(0.95)))

            // Dashed garland arcs across each bough
            let garlands: [(CGPoint, CGPoint, CGPoint, CGPoint)] = [
                (p(46, 60), p(58, 66), p(78, 66), p(90, 60)),
                (p(36, 92), p(52, 100), p(84, 100), p(100, 92)),
                (p(26, 124), p(48, 134), p(88, 134), p(110, 124))
            ]
            for (s, c1, c2, e) in garlands {
                var arc = Path()
                arc.move(to: s)
                arc.addCurve(to: e, control1: c1, control2: c2)
                context.stroke(
                    arc,
                    with: .color(ChristmasPalette.warmSnow.opacity(0.88)),
                    style: StrokeStyle(lineWidth: max(0.7, 1.4 * sx), dash: [2.2, 2.2])
                )
            }

            // Glowing golden 5-point star topper
            let starPoints: [CGPoint] = [
                p(68, 6), p(71.8, 14.5), p(81, 15.6), p(74.2, 21.8), p(76, 31),
                p(68, 26.4), p(60, 31), p(61.8, 21.8), p(55, 15.6), p(64.2, 14.5)
            ]
            var star = Path()
            for (idx, pt) in starPoints.enumerated() {
                if idx == 0 { star.move(to: pt) } else { star.addLine(to: pt) }
            }
            star.closeSubpath()
            let pulse = 0.72 + 0.28 * sin(time * 2.4)
            context.fill(
                Path(ellipseIn: CGRect(x: 54 * sx, y: 4 * sy, width: 28 * sx, height: 28 * sy)),
                with: .radialGradient(
                    Gradient(colors: [ChristmasPalette.goldStar.opacity(0.38 * pulse), .clear]),
                    center: p(68, 18),
                    startRadius: 1,
                    endRadius: 15 * sx
                )
            )
            context.fill(star, with: .color(ChristmasPalette.goldStar))
            context.stroke(star, with: .color(detailStroke), style: StrokeStyle(lineWidth: max(0.65, 1.2 * sx), lineJoin: .round))

            // Crimson & gold ornaments with subtle twinkle
            let baubles: [(CGFloat, CGFloat, CGFloat, Color, Double)] = [
                (62, 52, 4.2, ChristmasPalette.vintageCrimson, 0.3),
                (76, 78, 4.6, ChristmasPalette.goldStar, 1.5),
                (52, 86, 4.2, ChristmasPalette.vintageCrimson, 2.7),
                (84, 114, 5.0, ChristmasPalette.vintageCrimson, 3.8),
                (54, 118, 4.6, ChristmasPalette.goldStar, 4.9)
            ]
            for (bx, by, br, col, ph) in baubles {
                let glow = 0.78 + 0.22 * sin(time * 2.2 + ph)
                let rect = CGRect(x: (bx - br) * sx, y: (by - br) * sy, width: br * 2 * sx, height: br * 2 * sy)
                context.fill(Path(ellipseIn: rect), with: .color(col.opacity(glow)))
                context.stroke(Path(ellipseIn: rect), with: .color(ChristmasPalette.warmSnow), lineWidth: max(0.55, 1.0 * sx))
            }

            // Tree trunk
            let trunkRect = CGRect(x: 60 * sx, y: 134 * sy, width: 16 * sx, height: 20 * sy)
            context.fill(Path(trunkRect), with: .color(ChristmasPalette.trunkBrown))
            context.stroke(Path(trunkRect), with: .color(treeStroke), lineWidth: lw)

            // Right crimson gift box
            let giftR = CGRect(x: 86 * sx, y: 138 * sy, width: 22 * sx, height: 16 * sy)
            context.fill(Path(giftR), with: .color(ChristmasPalette.vintageCrimson))
            context.stroke(Path(giftR), with: .color(detailStroke), lineWidth: max(0.65, 1.2 * sx))
            var ribR = Path()
            ribR.move(to: p(97, 138)); ribR.addLine(to: p(97, 154))
            ribR.move(to: p(86, 146)); ribR.addLine(to: p(108, 146))
            context.stroke(ribR, with: .color(ChristmasPalette.warmSnow), lineWidth: max(0.65, 1.2 * sx))

            // Left gold gift box
            let giftL = CGRect(x: 28 * sx, y: 142 * sy, width: 18 * sx, height: 12 * sy)
            context.fill(Path(giftL), with: .color(ChristmasPalette.goldStar))
            context.stroke(Path(giftL), with: .color(detailStroke), lineWidth: max(0.65, 1.2 * sx))
            var ribL = Path()
            ribL.move(to: p(37, 142)); ribL.addLine(to: p(37, 154))
            context.stroke(ribL, with: .color(ChristmasPalette.warmSnow), lineWidth: max(0.65, 1.2 * sx))

            // Dashed snowy ground line
            var ground = Path()
            ground.move(to: p(12, 154))
            ground.addLine(to: p(124, 154))
            context.stroke(
                ground,
                with: .color(treeStroke.opacity(0.75)),
                style: StrokeStyle(lineWidth: max(0.7, 1.4 * sx), dash: [3.0, 2.5])
            )
        }
        .frame(width: width, height: height)
    }
}

struct ChristmasWreathIconView: View {
    var size: CGFloat = 30

    var body: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let center = CGPoint(x: w * 0.5, y: h * 0.52)
            let radius = min(w, h) * 0.34

            let ringRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.stroke(Path(ellipseIn: ringRect), with: .color(ChristmasPalette.pineGreen), lineWidth: size * 0.20)
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(ChristmasPalette.champagneOutline.opacity(0.85)),
                style: StrokeStyle(lineWidth: size * 0.08, lineCap: .round, dash: [2.8, 2.6])
            )

            for i in 0..<6 {
                let a = Double(i) * (.pi / 3.0) + 0.52
                let pt = CGPoint(x: center.x + cos(a) * radius, y: center.y + sin(a) * radius)
                let dotR = size * 0.055
                let col = (i % 2 == 0) ? ChristmasPalette.goldStar : ChristmasPalette.vintageCrimson
                context.fill(Path(ellipseIn: CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)), with: .color(col))
            }

            let bowPt = CGPoint(x: center.x, y: center.y - radius)
            for side in [-1.0, 1.0] {
                var loop = Path()
                loop.move(to: bowPt)
                loop.addCurve(
                    to: bowPt,
                    control1: CGPoint(x: bowPt.x + side * size * 0.25, y: bowPt.y - size * 0.15),
                    control2: CGPoint(x: bowPt.x + side * size * 0.23, y: bowPt.y + size * 0.13)
                )
                context.fill(loop, with: .color(ChristmasPalette.vintageCrimson))
            }
            let knotR = size * 0.07
            context.fill(
                Path(ellipseIn: CGRect(x: bowPt.x - knotR, y: bowPt.y - knotR, width: knotR * 2, height: knotR * 2)),
                with: .color(ChristmasPalette.lightDeepCrimson)
            )
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Sidebar Standalone Christmas Tree (No Greeting Card Box)

struct ChristmasSidebarCardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = ChristmasModuleManager.shared
    @State private var isHovered: Bool = false

    var body: some View {
        if manager.isEnabled && manager.easterEggsEnabled {
            let isLight = appState.isLightMode

            Button {
                manager.triggerSantaSleigh(showToast: true, appState: appState)
            } label: {
                TimelineView(.animation(minimumInterval: 0.12, paused: manager.shouldPauseAnimations)) { tl in
                    let t = tl.date.timeIntervalSinceReferenceDate
                    ChristmasTreeVectorView(
                        time: t,
                        width: 78,
                        height: 100,
                        isLightMode: isLight
                    )
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .scaleEffect(isHovered ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.16), value: isHovered)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { isHovered = $0 }
            .help(ChristmasStrings.t(.sidebarTooltip))
            .contextMenu {
                Button {
                    manager.triggerSantaSleigh(showToast: true, appState: appState)
                } label: {
                    Label(ChristmasStrings.t(.actionSummonSleigh), systemImage: "sparkles")
                }

                Button {
                    manager.triggerSnowSweep(showToast: true, appState: appState)
                } label: {
                    Label(ChristmasStrings.t(.actionSweepSnow), systemImage: "wind")
                }

                Button {
                    manager.toggleLightPalette()
                } label: {
                    Label(ChristmasStrings.t(.actionTogglePalette), systemImage: "lightbulb.fill")
                }

                Divider()

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        manager.isEnabled = false
                    }
                } label: {
                    Label(ChristmasStrings.t(.actionDisableModule), systemImage: "power")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }
}

// MARK: - Sidebar Header Santa Hat Badge (Clear of Traffic Lights)

struct ChristmasSidebarHeaderBadgeView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = ChristmasModuleManager.shared
    @State private var isHovered: Bool = false

    var body: some View {
        if manager.isEnabled && manager.easterEggsEnabled {
            Button {
                manager.triggerSnowSweep(showToast: true, appState: appState)
            } label: {
                SantaHatVectorView(
                    size: appState.isWindowFullScreen ? 18 : 22,
                    isLightMode: appState.isLightMode
                )
                .rotationEffect(.degrees(-12))
                .scaleEffect(isHovered ? 1.10 : 1.0)
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { isHovered = $0 }
            .help(ChristmasStrings.t(.actionSweepSnow))
            .padding(.leading, appState.isWindowFullScreen ? 0 : 76)
            .padding(.top, appState.isWindowFullScreen ? -2 : 2)
        }
    }
}

// MARK: - Settings Control Card (Canonical Donby Liquid Glass Card)

struct ChristmasSettingsCardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = ChristmasModuleManager.shared

    var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 14) {
            Text(ChristmasStrings.t(.moduleSection))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))

            HStack(spacing: 12) {
                ChristmasWreathIconView(size: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(ChristmasStrings.t(.moduleTitle))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(ChristmasStrings.t(.moduleSubtitle))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                Toggle("", isOn: $manager.isEnabled)
                    .labelsHidden()
                    .toggleStyle(
                        DonbySwitchToggleStyle(
                            isLightMode: isLight,
                            accentColor: appState.accentColor,
                            accentTextColor: appState.accentTextColor
                        )
                    )
            }

            if manager.isEnabled {
                Divider().opacity(isLight ? 0.28 : 0.12)

                HStack {
                    Text(ChristmasStrings.t(.snowIntensity))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Spacer()
                    DonbySegmentedControl(
                        options: ChristmasSnowIntensity.allCases,
                        selection: $manager.snowIntensity,
                        isLightMode: isLight,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 11.5
                    ) { $0.title }
                }

                HStack {
                    Text(ChristmasStrings.t(.lightPalette))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Spacer()
                    DonbySegmentedControl(
                        options: ChristmasLightPalette.allCases,
                        selection: $manager.lightPalette,
                        isLightMode: isLight,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 11.5
                    ) { $0.title }
                }

                Divider().opacity(isLight ? 0.24 : 0.10)

                VStack(alignment: .leading, spacing: 10) {
                    featureToggleRow(title: ChristmasStrings.t(.toggleSnowfall), isOn: $manager.snowfallEnabled)
                    featureToggleRow(title: ChristmasStrings.t(.toggleAccumulation), isOn: $manager.snowAccumulationEnabled)
                    featureToggleRow(title: ChristmasStrings.t(.toggleGarlandLights), isOn: $manager.lightsAndGarlandEnabled)
                    featureToggleRow(title: ChristmasStrings.t(.toggleEasterEggs), isOn: $manager.easterEggsEnabled)
                    if manager.easterEggsEnabled {
                        Text(ChristmasStrings.t(.christmasDayAutoHint))
                            .font(.system(size: 11))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider().opacity(isLight ? 0.24 : 0.10)

                HStack(spacing: 10) {
                    LiquidGlassCapsuleButton(
                        title: ChristmasStrings.t(.actionSummonSleigh),
                        systemImage: "sparkles",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        manager.triggerSantaSleigh(showToast: true, appState: appState)
                    }

                    LiquidGlassCapsuleButton(
                        title: ChristmasStrings.t(.actionSweepSnow),
                        systemImage: "wind",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        manager.triggerSnowSweep(showToast: true, appState: appState)
                    }

                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(DonbyGlassPalette.cardBackground(for: style))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: style == .lightFrosted ? 0.9 : 0.6)
        )
        .shadow(color: DonbyGlassPalette.cardShadow(for: style), radius: style == .lightFrosted ? 8 : 0, y: style == .lightFrosted ? 2 : 0)
        .animation(.easeOut(duration: 0.18), value: manager.isEnabled)
    }

    private func featureToggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: appState.surfaceStyle))
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(
                    DonbySwitchToggleStyle(
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        compact: true
                    )
                )
        }
    }
}
#endif
