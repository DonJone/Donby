import SwiftUI
import AppKit
import DonbyCore

// MARK: - Optical Frosted Glass Surface System
// Replaces flat milky-white plastic discs over behind-window vibrancy with physically layered
// smoked/crystal glass cores, top-dome caustic sheen, directional Fresnel rims, and crisp contact hairlines.

public struct DonbyOpticalGlassShapeBackground<S: InsettableShape>: View {
    public let shape: S
    public let isLight: Bool
    public let isFrosted: Bool
    public let isHovered: Bool
    public let isActive: Bool
    public var isRect: Bool = false
    public var tint: Color? = nil

    public init(
        shape: S,
        isLight: Bool,
        isFrosted: Bool,
        isHovered: Bool = false,
        isActive: Bool = false,
        isRect: Bool = false,
        tint: Color? = nil
    ) {
        self.shape = shape
        self.isLight = isLight
        self.isFrosted = isFrosted
        self.isHovered = isHovered
        self.isActive = isActive
        self.isRect = isRect
        self.tint = tint
    }

    private var lit: Bool { isHovered || isActive }

    public var body: some View {
        if let tint {
            ZStack {
                shape
                    .fill(tint)
                    .shadow(color: tint.opacity(lit ? 0.34 : 0.20), radius: lit ? 5 : 2.5, y: lit ? 2 : 1)
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
            }
        } else if isFrosted {
            frostedBody
        } else {
            solidBody
        }
    }

    @ViewBuilder
    private var frostedBody: some View {
        if isLight {
            // Crystal-clear translucent quartz lens: low mid-opacity so desktop vibrancy refracts cleanly
            let topAlpha: Double = isRect ? (lit ? 0.64 : 0.48) : (lit ? 0.72 : 0.54)
            let midAlpha: Double = isRect ? (lit ? 0.38 : 0.26) : (lit ? 0.44 : 0.28)
            let botAlpha: Double = isRect ? (lit ? 0.48 : 0.34) : (lit ? 0.56 : 0.38)
            ZStack {
                shape
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(topAlpha), location: 0.0),
                                .init(color: Color.white.opacity(midAlpha), location: 0.52),
                                .init(color: Color.white.opacity(botAlpha), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: Color.black.opacity(lit ? 0.13 : 0.075), radius: lit ? 6 : 3.5, y: lit ? 2.0 : 1.5)

                shape
                    .fill(
                        RadialGradient(
                            colors: [Color.white.opacity(lit ? 0.58 : 0.42), .clear],
                            center: UnitPoint(x: 0.5, y: 0.04),
                            startRadius: 0,
                            endRadius: isRect ? 60 : 22
                        )
                    )

                // Directional Fresnel inner specular rim (top bright, sides transparent, bottom soft bounce)
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(lit ? 0.98 : 0.92), location: 0.0),
                                .init(color: Color.white.opacity(0.30), location: 0.34),
                                .init(color: Color.white.opacity(0.12), location: 0.68),
                                .init(color: Color.white.opacity(0.54), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )

                // Razor-thin outer ambient hairline separating clear glass from bright desktop patches
                shape
                    .stroke(Color.black.opacity(lit ? 0.12 : 0.085), lineWidth: 0.5)
            }
        } else {
            // Smoked obsidian optical lens: grounded dark translucent core + crisp overhead Fresnel catch-light
            let topBase: Double = isRect ? (lit ? 0.46 : 0.34) : (lit ? 0.54 : 0.42)
            let botBase: Double = isRect ? (lit ? 0.56 : 0.44) : (lit ? 0.64 : 0.52)
            ZStack {
                shape
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.13, green: 0.14, blue: 0.17).opacity(topBase),
                                Color(red: 0.045, green: 0.05, blue: 0.07).opacity(botBase)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: Color.black.opacity(lit ? 0.38 : 0.26), radius: lit ? 6 : 3.5, y: lit ? 2.5 : 1.5)

                // Top-dome optical caustic sheen
                shape
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.white.opacity(lit ? 0.22 : 0.13),
                                Color.white.opacity(lit ? 0.045 : 0.015),
                                .clear
                            ],
                            center: UnitPoint(x: 0.5, y: 0.05),
                            startRadius: 0,
                            endRadius: isRect ? 68 : 24
                        )
                    )

                // Directional Fresnel specular rim
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(lit ? 0.50 : 0.34), location: 0.0),
                                .init(color: Color.white.opacity(lit ? 0.16 : 0.095), location: 0.30),
                                .init(color: Color.white.opacity(0.025), location: 0.68),
                                .init(color: Color.white.opacity(lit ? 0.20 : 0.12), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.80
                    )

                // Outer contact hairline for clean contrast over bright blurred desktop highlights
                shape
                    .stroke(Color.black.opacity(0.44), lineWidth: 0.5)
            }
        }
    }

    @ViewBuilder
    private var solidBody: some View {
        if isLight {
            ZStack {
                shape
                    .fill(Color.white.opacity(isRect ? (lit ? 0.96 : 0.90) : (lit ? 1.0 : 0.96)))
                    .shadow(color: Color.black.opacity(lit ? 0.08 : 0.05), radius: lit ? 4 : 2, y: 1)
                shape
                    .strokeBorder(Color.black.opacity(lit ? 0.09 : 0.06), lineWidth: 0.65)
            }
        } else {
            let base = isRect
                ? Color(red: 0.145, green: 0.160, blue: 0.205)
                : Color(red: 0.175, green: 0.186, blue: 0.224)
            ZStack {
                shape
                    .fill(base.opacity(lit ? 1.0 : 0.92))
                    .shadow(color: Color.black.opacity(lit ? 0.28 : 0.20), radius: lit ? 4.5 : 2.5, y: 1.5)
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(lit ? 0.24 : 0.15),
                                Color.white.opacity(lit ? 0.08 : 0.04)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.65
                    )
            }
        }
    }
}

/// Shared optical glass circle surface for DetailView / hero action circles (`LiquidGlassCircleButton`, `LiquidGlassCircleMenu`).
/// Preserves high-contrast dark icons while replacing flat chalky white discs with crisp specular-beveled glass in frosted modes.
public struct DonbyHeroGlassCircleBackground: View {
    public let isFrosted: Bool
    public let isHovered: Bool

    public init(isFrosted: Bool, isHovered: Bool) {
        self.isFrosted = isFrosted
        self.isHovered = isHovered
    }

    public var body: some View {
        ZStack {
            if isFrosted {
                Circle()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(isHovered ? 0.96 : 0.86), location: 0.0),
                                .init(color: Color.white.opacity(isHovered ? 0.88 : 0.74), location: 0.55),
                                .init(color: Color.white.opacity(isHovered ? 0.92 : 0.80), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: Color.black.opacity(isHovered ? 0.26 : 0.16), radius: isHovered ? 8 : 5, y: 2.5)
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.98), location: 0.0),
                                .init(color: Color.white.opacity(0.38), location: 0.40),
                                .init(color: Color.black.opacity(0.08), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            } else {
                Circle()
                    .fill(Color.white.opacity(isHovered ? 1.0 : 0.95))
                    .shadow(color: Color.black.opacity(isHovered ? 0.20 : 0.11), radius: isHovered ? 6 : 4, y: 2)
                Circle()
                    .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.65)
            }
        }
    }
}
