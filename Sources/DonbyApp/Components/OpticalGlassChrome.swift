import SwiftUI
import AppKit
import DonbyCore

// MARK: - Flat Translucent Frosted Glass Surface System
// Keeps frosted circular/capsule/rect controls genuinely flat and airy over behind-window vibrancy:
// pure uniform translucent fills + single 0.5pt hairline border, with zero 3D dome sheen, gradients, or drop shadows.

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
                    .fill(tint.opacity(lit ? 0.94 : 0.86))
                shape
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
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
            let fillOpacity: Double = isRect
                ? (lit ? 0.38 : 0.22)
                : (lit ? 0.44 : 0.26)
            ZStack {
                shape
                    .fill(Color.white.opacity(fillOpacity))
                shape
                    .strokeBorder(Color.black.opacity(lit ? 0.13 : 0.08), lineWidth: 0.5)
            }
        } else {
            let fillOpacity: Double = isRect
                ? (lit ? 0.11 : 0.055)
                : (lit ? 0.14 : 0.07)
            ZStack {
                shape
                    .fill(Color.white.opacity(fillOpacity))
                shape
                    .strokeBorder(Color.white.opacity(lit ? 0.20 : 0.11), lineWidth: 0.5)
            }
        }
    }

    @ViewBuilder
    private var solidBody: some View {
        if isLight {
            ZStack {
                shape
                    .fill(Color.white.opacity(isRect ? (lit ? 0.96 : 0.88) : (lit ? 1.0 : 0.92)))
                shape
                    .strokeBorder(Color.black.opacity(lit ? 0.11 : 0.07), lineWidth: 0.5)
            }
        } else {
            let base = isRect
                ? Color(red: 0.145, green: 0.160, blue: 0.205)
                : Color(red: 0.162, green: 0.175, blue: 0.214)
            ZStack {
                shape
                    .fill(base.opacity(lit ? 0.96 : 0.86))
                shape
                    .strokeBorder(Color.white.opacity(lit ? 0.16 : 0.09), lineWidth: 0.5)
            }
        }
    }
}

/// Flat translucent circle surface for DetailView / hero action circles (`LiquidGlassCircleButton`, `LiquidGlassCircleMenu`).
/// Preserves high-contrast dark icons while remaining flat and clean with zero gradient bevel or drop shadow.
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
                    .fill(Color.white.opacity(isHovered ? 0.86 : 0.72))
                Circle()
                    .strokeBorder(Color.black.opacity(isHovered ? 0.10 : 0.06), lineWidth: 0.5)
            } else {
                Circle()
                    .fill(Color.white.opacity(isHovered ? 1.0 : 0.92))
                Circle()
                    .strokeBorder(Color.black.opacity(0.07), lineWidth: 0.5)
            }
        }
    }
}
