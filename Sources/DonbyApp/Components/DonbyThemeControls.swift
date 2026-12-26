import SwiftUI
import AppKit
import DonbyCore

private struct DonbySurfaceStyleKey: EnvironmentKey {
    static let defaultValue: DonbySurfaceStyle = .light
}

public extension EnvironmentValues {
    var donbySurfaceStyle: DonbySurfaceStyle {
        get { self[DonbySurfaceStyleKey.self] }
        set { self[DonbySurfaceStyleKey.self] = newValue }
    }
}

public enum DonbyGlassPalette {
    /// Refined midnight-slate dark canvas (#181B24)
    public static let canvasDark = Color(red: 0.094, green: 0.106, blue: 0.141)
    /// Legacy alias kept aligned with `canvasDark`
    public static let canvasBlack = canvasDark
    /// Clean Light Mode canvas (#F1F2F5)
    public static let canvasLight = Color(red: 0.945, green: 0.948, blue: 0.960)
    /// Refined dark sidebar surface (#1D2029)
    public static let sidebarDark = Color(red: 0.114, green: 0.125, blue: 0.161)
    /// Clean light sidebar surface (#EBECEF)
    public static let sidebarLight = Color(red: 0.920, green: 0.925, blue: 0.940)
    /// Elevated slate card surface (#202430)
    public static let cardDark = Color(red: 0.125, green: 0.141, blue: 0.188)
    /// Canonical dark frosted backdrop veil shared by sheets and cinema panels
    public static let frostedDarkTint = Color(red: 0.08, green: 0.09, blue: 0.13)

    public static func solidCanvas(for style: DonbySurfaceStyle) -> Color {
        style.isLight ? canvasLight : canvasDark
    }

    public static func solidCanvasNSColor(for style: DonbySurfaceStyle) -> NSColor {
        style.isLight
            ? NSColor(srgbRed: 0.945, green: 0.948, blue: 0.960, alpha: 1.0)
            : NSColor(srgbRed: 0.094, green: 0.106, blue: 0.141, alpha: 1.0)
    }

    /// Content canvas fill: opaque in solid modes, transparent in frosted modes so the behind-window vibrancy shines through.
    public static func canvas(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return canvasLight
        case .dark: return canvasDark
        case .lightFrosted, .darkFrosted: return .clear
        }
    }

    public static func canvas(isLight: Bool) -> Color {
        isLight ? canvasLight : canvasDark
    }

    public static func sidebar(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return sidebarLight
        case .dark: return sidebarDark
        case .lightFrosted: return Color.white.opacity(0.09)
        case .darkFrosted: return Color.white.opacity(0.03)
        }
    }

    public static func sidebar(isLight: Bool) -> Color {
        isLight ? sidebarLight : sidebarDark
    }

    public static func cardBackground(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return Color.white.opacity(0.86)
        case .lightFrosted: return Color.white.opacity(0.70)
        case .dark: return cardDark
        case .darkFrosted: return Color.white.opacity(0.085)
        }
    }

    public static func cardBackground(isLight: Bool) -> Color {
        isLight ? Color.white.opacity(0.86) : cardDark
    }

    public static func cardBorder(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return Color.black.opacity(0.08)
        case .lightFrosted: return Color.white.opacity(0.92)
        case .dark: return Color.white.opacity(0.08)
        case .darkFrosted: return Color.white.opacity(0.16)
        }
    }

    public static func cardShadow(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .lightFrosted: return Color.black.opacity(0.065)
        case .light, .dark, .darkFrosted: return .clear
        }
    }

    public static func sidebarSelectedForeground(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .lightFrosted: return Color(red: 0.08, green: 0.09, blue: 0.11)
        case .light, .dark, .darkFrosted: return .white
        }
    }

    public static func primaryText(for style: DonbySurfaceStyle) -> Color {
        style.isLight ? Color(red: 0.09, green: 0.09, blue: 0.11) : Color.white
    }

    public static func primaryText(isLight: Bool) -> Color {
        isLight ? Color(red: 0.10, green: 0.10, blue: 0.12) : Color.white
    }

    public static func secondaryText(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return Color(red: 0.42, green: 0.42, blue: 0.46)
        case .lightFrosted: return Color(red: 0.27, green: 0.29, blue: 0.34)
        case .dark: return Color(white: 0.62)
        case .darkFrosted: return Color.white.opacity(0.74)
        }
    }

    public static func secondaryText(isLight: Bool) -> Color {
        isLight ? Color(red: 0.42, green: 0.42, blue: 0.46) : Color(white: 0.62)
    }

    public static func separator(for style: DonbySurfaceStyle) -> Color {
        switch style {
        case .light: return Color.black.opacity(0.08)
        case .lightFrosted: return Color.black.opacity(0.075)
        case .dark: return Color.white.opacity(0.075)
        case .darkFrosted: return Color.white.opacity(0.12)
        }
    }

    public static func separator(isLight: Bool) -> Color {
        isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.075)
    }
}

/// Renders either a solid theme canvas/sidebar or a seamless unified macOS behind-window frosted glass surface.
public struct DonbyWindowBackdrop: View {
    public enum Role {
        case window
        case canvas
        case sidebar
        case sheet
        /// Always-dark frosted cinema overlay (player drawers and popovers over live video).
        case cinemaPanel
    }

    public let style: DonbySurfaceStyle
    public var role: Role = .canvas

    public init(style: DonbySurfaceStyle, role: Role = .canvas) {
        self.style = style
        self.role = role
    }

    public var body: some View {
        if role == .cinemaPanel {
            ZStack {
                DonbyVisualEffectView(material: .hudWindow, blendingMode: .withinWindow, isLight: false)
                DonbyGlassPalette.frostedDarkTint.opacity(0.36)
            }
        } else {
            resolvedWindowBackdrop
        }
    }

    @ViewBuilder
    private var resolvedWindowBackdrop: some View {
        switch style {
        case .light:
            switch role {
            case .sidebar:
                ZStack {
                    DonbyVisualEffectView(material: .sidebar, blendingMode: .behindWindow, isLight: true)
                    DonbyGlassPalette.sidebarLight.opacity(0.45)
                }
            case .window, .canvas, .sheet, .cinemaPanel:
                DonbyGlassPalette.canvasLight
            }
        case .dark:
            switch role {
            case .sidebar:
                DonbyGlassPalette.sidebarDark
            case .window, .canvas, .sheet, .cinemaPanel:
                DonbyGlassPalette.canvasDark
            }
        case .lightFrosted:
            switch role {
            case .window:
                ZStack {
                    DonbyVisualEffectView(material: .popover, blendingMode: .behindWindow, isLight: true)
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.18),
                            Color(red: 0.94, green: 0.97, blue: 1.0).opacity(0.06),
                            Color(red: 1.0, green: 0.96, blue: 0.98).opacity(0.08),
                            Color.white.opacity(0.14)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            case .sidebar:
                Color.white.opacity(0.10)
            case .canvas:
                Color.clear
            case .sheet, .cinemaPanel:
                ZStack {
                    DonbyVisualEffectView(material: .popover, blendingMode: .behindWindow, isLight: true)
                    Color.white.opacity(0.36)
                }
            }
        case .darkFrosted:
            switch role {
            case .window:
                ZStack {
                    DonbyVisualEffectView(material: .hudWindow, blendingMode: .behindWindow, isLight: false)
                    DonbyGlassPalette.frostedDarkTint.opacity(0.18)
                }
            case .sidebar:
                Color.white.opacity(0.035)
            case .canvas:
                Color.clear
            case .sheet, .cinemaPanel:
                ZStack {
                    DonbyVisualEffectView(material: .hudWindow, blendingMode: .behindWindow, isLight: false)
                    DonbyGlassPalette.frostedDarkTint.opacity(0.32)
                }
            }
        }
    }
}

/// Syncs hosting NSWindow opacity, background color, and explicit Aqua/DarkAqua appearance with the active surface style.
public struct DonbyPanelShell<HeaderTrailing: View, Content: View>: View {
    private let title: String
    private let subtitle: String?
    private let surfaceStyle: DonbySurfaceStyle
    private let backdropRole: DonbyWindowBackdrop.Role
    private let width: CGFloat?
    private let cornerRadius: CGFloat
    private let padding: CGFloat
    private let spacing: CGFloat
    private let showsBorder: Bool
    private let fillsHeight: Bool
    private let headerTrailing: HeaderTrailing
    private let content: Content

    public init(
        title: String,
        subtitle: String? = nil,
        surfaceStyle: DonbySurfaceStyle = .darkFrosted,
        backdropRole: DonbyWindowBackdrop.Role = .cinemaPanel,
        width: CGFloat? = nil,
        cornerRadius: CGFloat = 16,
        padding: CGFloat = 18,
        spacing: CGFloat = 14,
        showsBorder: Bool = true,
        fillsHeight: Bool = false,
        @ViewBuilder headerTrailing: () -> HeaderTrailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.surfaceStyle = surfaceStyle
        self.backdropRole = backdropRole
        self.width = width
        self.cornerRadius = cornerRadius
        self.padding = padding
        self.spacing = spacing
        self.showsBorder = showsBorder
        self.fillsHeight = fillsHeight
        self.headerTrailing = headerTrailing()
        self.content = content()
    }

    private var isLight: Bool {
        backdropRole != .cinemaPanel && surfaceStyle.isLight
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: subtitle == nil ? .center : .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight))
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                headerTrailing
            }
            content
        }
        .padding(padding)
        .frame(width: width)
        .frame(maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
        .background(DonbyWindowBackdrop(style: surfaceStyle, role: backdropRole))
        .clipShape(shape)
        .overlay(
            Group {
                if showsBorder {
                    shape.strokeBorder(
                        DonbyGlassPalette.cardBorder(for: backdropRole == .cinemaPanel ? .darkFrosted : surfaceStyle),
                        lineWidth: 0.8
                    )
                }
            }
        )
    }
}

public extension DonbyPanelShell where HeaderTrailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        surfaceStyle: DonbySurfaceStyle = .darkFrosted,
        backdropRole: DonbyWindowBackdrop.Role = .cinemaPanel,
        width: CGFloat? = nil,
        cornerRadius: CGFloat = 16,
        padding: CGFloat = 18,
        spacing: CGFloat = 14,
        showsBorder: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title, subtitle: subtitle, surfaceStyle: surfaceStyle, backdropRole: backdropRole,
            width: width, cornerRadius: cornerRadius, padding: padding, spacing: spacing,
            showsBorder: showsBorder, headerTrailing: { EmptyView() }, content: content
        )
    }
}

public struct DonbyWindowAppearanceBridge: NSViewRepresentable {
    public let style: DonbySurfaceStyle
    public let appearanceMode: AppAppearanceMode

    public init(style: DonbySurfaceStyle, appearanceMode: AppAppearanceMode) {
        self.style = style
        self.appearanceMode = appearanceMode
    }

    public func makeNSView(context: Context) -> WindowBridgeNSView {
        let view = WindowBridgeNSView()
        view.style = style
        view.appearanceMode = appearanceMode
        return view
    }

    public func updateNSView(_ nsView: WindowBridgeNSView, context: Context) {
        nsView.style = style
        nsView.appearanceMode = appearanceMode
        nsView.applyToWindowIfPossible()
    }

    public final class WindowBridgeNSView: NSView {
        var style: DonbySurfaceStyle = .light
        var appearanceMode: AppAppearanceMode = .light

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyToWindowIfPossible()
        }

        func applyToWindowIfPossible() {
            guard let window else { return }
            let targetOpaque = !style.isFrosted
            let targetBG: NSColor = style.isFrosted
                ? .clear
                : DonbyGlassPalette.solidCanvasNSColor(for: style)
            let targetAppearance: NSAppearance? = {
                switch appearanceMode {
                case .light, .lightFrosted: return NSAppearance(named: .aqua)
                case .dark, .darkFrosted: return NSAppearance(named: .darkAqua)
                case .auto: return nil
                }
            }()

            let opacityChanged = (window.isOpaque != targetOpaque)
            if opacityChanged {
                window.isOpaque = targetOpaque
            }
            if window.backgroundColor != targetBG {
                window.backgroundColor = targetBG
            }
            if window.appearance?.name != targetAppearance?.name {
                window.appearance = targetAppearance
            }
            if opacityChanged {
                window.invalidateShadow()
            }
        }
    }
}

/// Theme-faithful Donby Liquid Glass segmented control (replaces macOS default blue `.segmented` Picker).
public struct DonbySegmentedControl<Option: Hashable>: View {
    public let options: [Option]
    @Binding public var selection: Option
    public let title: (Option) -> String
    public let isLightMode: Bool
    public let accentColor: Color
    public let accentTextColor: Color
    public var fontSize: CGFloat = 12
    public var horizontalPadding: CGFloat = 11
    public var verticalPadding: CGFloat = 5
    public var expandsEqually: Bool = false

    public init(
        options: [Option],
        selection: Binding<Option>,
        isLightMode: Bool,
        accentColor: Color,
        accentTextColor: Color,
        fontSize: CGFloat = 12,
        horizontalPadding: CGFloat = 11,
        verticalPadding: CGFloat = 5,
        expandsEqually: Bool = false,
        title: @escaping (Option) -> String
    ) {
        self.options = options
        self._selection = selection
        self.isLightMode = isLightMode
        self.accentColor = accentColor
        self.accentTextColor = accentTextColor
        self.fontSize = fontSize
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.expandsEqually = expandsEqually
        self.title = title
    }

    public var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { opt in
                let isSelected = (selection == opt)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = opt
                    }
                } label: {
                    Text(title(opt))
                        .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? accentTextColor
                                : DonbyGlassPalette.secondaryText(isLight: isLightMode)
                        )
                        .lineLimit(1)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, verticalPadding)
                        .frame(maxWidth: expandsEqually ? .infinity : nil, minHeight: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .fill(isSelected ? accentColor : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.065))
        )
    }
}

/// Theme-faithful Donby Checkbox ToggleStyle (replaces macOS default blue `.checkbox` Toggle).
public struct DonbyCheckboxToggleStyle: ToggleStyle {
    public let isLightMode: Bool
    public let accentColor: Color
    public let accentTextColor: Color

    public init(isLightMode: Bool, accentColor: Color, accentTextColor: Color) {
        self.isLightMode = isLightMode
        self.accentColor = accentColor
        self.accentTextColor = accentTextColor
    }

    public func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.12)) {
                configuration.isOn.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(
                            configuration.isOn
                                ? accentColor
                                : (isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                        )
                        .frame(width: 15, height: 15)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(
                                    configuration.isOn
                                        ? accentColor
                                        : (isLightMode ? Color.black.opacity(0.18) : Color.white.opacity(0.22)),
                                    lineWidth: 0.85
                                )
                        )

                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(accentTextColor)
                    }
                }

                configuration.label
            }
            .frame(minWidth: 24, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(configuration.isOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityValue(configuration.isOn ? L10n.t("settings.theme.text.002", "已选中") : L10n.t("settings.theme.text.001", "未选中"))
    }
}

/// Theme-faithful Donby Switch ToggleStyle (replaces macOS default blue `.switch` Toggle).
public struct DonbySwitchToggleStyle: ToggleStyle {
    public let isLightMode: Bool
    public let accentColor: Color
    public let accentTextColor: Color
    public var compact: Bool = false

    public init(isLightMode: Bool, accentColor: Color, accentTextColor: Color, compact: Bool = false) {
        self.isLightMode = isLightMode
        self.accentColor = accentColor
        self.accentTextColor = accentTextColor
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        let trackWidth: CGFloat = compact ? 28 : 34
        let trackHeight: CGFloat = compact ? 16 : 19
        let thumbSize: CGFloat = compact ? 12 : 15
        let thumbOffset: CGFloat = (trackWidth - thumbSize) * 0.5 - 2

        Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                configuration.isOn.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                configuration.label

                ZStack {
                    Capsule(style: .continuous)
                        .fill(
                            configuration.isOn
                                ? accentColor
                                : (isLightMode ? Color.black.opacity(0.14) : Color.white.opacity(0.18))
                        )
                        .frame(width: trackWidth, height: trackHeight)

                    Circle()
                        .fill(configuration.isOn ? accentTextColor : Color.white)
                        .shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.5)
                        .frame(width: thumbSize, height: thumbSize)
                        .offset(x: configuration.isOn ? thumbOffset : -thumbOffset)
                }
            }
            .frame(minWidth: 24, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(configuration.isOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityValue(configuration.isOn ? L10n.t("settings.theme.text.004", "已开启") : L10n.t("settings.theme.text.003", "已关闭"))
    }
}

/// Theme-faithful Donby Slider (replaces macOS default blue NSSlider track).
public struct DonbySlider: View {
    @Binding public var value: Double
    public let range: ClosedRange<Double>
    public var step: Double? = nil
    public let isLightMode: Bool
    public let accentColor: Color
    public var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var isDragging: Bool = false

    public init(
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        step: Double? = nil,
        isLightMode: Bool,
        accentColor: Color,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.step = step
        self.isLightMode = isLightMode
        self.accentColor = accentColor
        self.onEditingChanged = onEditingChanged
    }

    private var fraction: Double {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        return min(1.0, max(0.0, (value - range.lowerBound) / span))
    }

    private var formattedAccessibilityValue: String {
        if let step, step >= 1.0 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.2f", value)
    }

    public var body: some View {
        GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            let thumbDiameter: CGFloat = 13
            let usableWidth = max(1, trackWidth - thumbDiameter)
            let fillWidth = max(thumbDiameter * 0.5, CGFloat(fraction) * usableWidth + thumbDiameter * 0.5)
            let thumbX = CGFloat(fraction) * usableWidth

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.16))
                    .frame(height: 4)

                Capsule(style: .continuous)
                    .fill(accentColor)
                    .frame(width: fillWidth, height: 4)

                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle()
                            .strokeBorder(isLightMode ? Color.black.opacity(0.16) : Color.black.opacity(0.28), lineWidth: 0.7)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 2, y: 0.8)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .offset(x: thumbX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        let ratio = min(1.0, max(0.0, Double((gesture.location.x - thumbDiameter * 0.5) / usableWidth)))
                        var next = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
                        if let step, step > 0 {
                            next = (next / step).rounded() * step
                        }
                        let clamped = min(range.upperBound, max(range.lowerBound, next))
                        if abs(clamped - value) > 1e-9 {
                            value = clamped
                        }
                    }
                    .onEnded { _ in
                        if isDragging {
                            isDragging = false
                            onEditingChanged?(false)
                        }
                    }
            )
        }
        .frame(height: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityValue(formattedAccessibilityValue)
        .accessibilityAdjustableAction { direction in
            let delta = step ?? max((range.upperBound - range.lowerBound) / 20.0, 0.01)
            let next: Double
            switch direction {
            case .increment:
                next = min(range.upperBound, value + delta)
            case .decrement:
                next = max(range.lowerBound, value - delta)
            @unknown default:
                return
            }
            if abs(next - value) > 1e-9 {
                onEditingChanged?(true)
                value = next
                onEditingChanged?(false)
            }
        }
    }
}

private struct DonbyFlatTextFieldModifier: ViewModifier {
    let isLight: Bool
    let cornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .donbyFocusEffectDisabled()
            .focused($isFocused)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(isLight ? Color.black.opacity(0.03) : Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isFocused
                            ? (isLight ? Color.black.opacity(0.42) : Color.white.opacity(0.48))
                            : DonbyGlassPalette.separator(isLight: isLight),
                        lineWidth: isFocused ? 1.2 : 0.65
                    )
            )
    }
}

public extension View {
    /// Clean flat Donby text field styling without macOS default bright-blue focus rings.
    func donbyFlatTextField(isLight: Bool, cornerRadius: CGFloat = 9, horizontalPadding: CGFloat = 11, verticalPadding: CGFloat = 8) -> some View {
        self.modifier(
            DonbyFlatTextFieldModifier(
                isLight: isLight,
                cornerRadius: cornerRadius,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding
            )
        )
    }

    @ViewBuilder
    func donbyFocusEffectDisabled() -> some View {
        if #available(macOS 14.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }

    @ViewBuilder
    func donbyOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}
