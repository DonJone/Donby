import SwiftUI
import DonbyCore

// MARK: - Dark Cinema Panel Design Tokens (Aligned with WatchPartyLobbySheet / DonbyGlassPalette)

/// Canonical visual tokens for dark cinema panels (player drawers, popovers, and stage overlays).
/// Matches the clean, borderless matte-dark + high-contrast solid-white-pill visual grammar of
/// `WatchPartyLobbySheet` and `DonbyGlassPalette` (never `.ultraThinMaterial`, zero wireframe clutter).
public enum DonbyPanelTokens {
    /// Single source of truth for dark cinema panel backdrop tint (shared with `DonbyGlassPalette`).
    public static let backdropTintColor = DonbyGlassPalette.frostedDarkTint
    public static let backdropTintOpacity: Double = 0.36
    public static let surfaceBorder = DonbyGlassPalette.cardBorder(for: .darkFrosted)
    public static let surfaceRadius: CGFloat = 16
    public static let popoverRadius: CGFloat = 16

    /// Soft borderless recessed card surface over frosted dark glass.
    public static let cardFill = Color.white.opacity(0.06)
    public static let cardRadius: CGFloat = 12
    public static let cardPadding: CGFloat = 12

    /// Borderless selectable rows with crisp hover and selected contrast.
    public static let rowRadius: CGFloat = 9
    public static let rowIdleFill = Color.clear
    public static let rowHoverFill = Color.white.opacity(0.075)

    /// Borderless recessed segmented control track + solid high-contrast active thumb.
    public static let controlTrackFill = Color.white.opacity(0.065)
    public static let controlRadius: CGFloat = 10
    public static let controlThumbRadius: CGFloat = 7.5

    public static let activeInkOnLight = Color(white: 0.08)
    public static let dividerColor = Color.white.opacity(0.07)

    public static var semanticError: Color {
        Color(
            red: DonbySemanticPalette.errorRedRGB.r,
            green: DonbySemanticPalette.errorRedRGB.g,
            blue: DonbySemanticPalette.errorRedRGB.b
        )
    }

    /// Solid high-contrast active pill fill (pure white in monochrome, accent in colored themes).
    public static func activePillFill(accentTint: Color, isMonochrome: Bool) -> Color {
        isMonochrome ? .white : accentTint
    }

    public static func activePillForeground(isMonochrome: Bool) -> Color {
        isMonochrome ? activeInkOnLight : .white
    }

    /// Subtle elevated surface for selected list rows (keeps row typography crisp without harsh outlines).
    public static func selectedRowFill(accentTint: Color, isMonochrome: Bool) -> Color {
        isMonochrome ? Color.white.opacity(0.13) : accentTint.opacity(0.20)
    }
}

// MARK: - Unified Panel Backdrop

/// Canonical frosted dark glass surface delegating to `DonbyWindowBackdrop(..., role: .cinemaPanel)`.
public struct DonbyPanelBackdrop: View {
    private let tintOpacity: Double?

    public init(tintOpacity: Double? = nil) {
        self.tintOpacity = tintOpacity
    }

    public var body: some View {
        if let tintOpacity, abs(tintOpacity - DonbyPanelTokens.backdropTintOpacity) > 0.001 {
            ZStack {
                DonbyVisualEffectView(material: .hudWindow, blendingMode: .withinWindow, isLight: false)
                DonbyPanelTokens.backdropTintColor.opacity(tintOpacity)
            }
        } else {
            DonbyWindowBackdrop(style: .darkFrosted, role: .cinemaPanel)
        }
    }
}

// MARK: - Panel Card & Section Header

/// Canonical borderless recessed card container for dark cinema panels.
public struct DonbyPanelCard<Content: View>: View {
    private let spacing: CGFloat
    private let padding: CGFloat
    private let content: Content

    public init(
        spacing: CGFloat = 10,
        padding: CGFloat = DonbyPanelTokens.cardPadding,
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DonbyPanelTokens.cardRadius, style: .continuous)
                .fill(DonbyPanelTokens.cardFill)
        )
    }
}

/// Standardized card section header with optional icon, item count, and trailing control.
public struct DonbyPanelSectionHeader<Trailing: View>: View {
    private let title: String
    private let systemImage: String?
    private let count: Int?
    private let trailing: Trailing

    public init(
        _ title: String,
        systemImage: String? = nil,
        count: Int? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.systemImage = systemImage
        self.count = count
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
            if let count {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.50))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            Spacer(minLength: 6)
            trailing
        }
    }
}

public extension DonbyPanelSectionHeader where Trailing == EmptyView {
    init(_ title: String, systemImage: String? = nil, count: Int? = nil) {
        self.init(title, systemImage: systemImage, count: count) { EmptyView() }
    }
}

// MARK: - Segmented Control

/// Unified high-contrast segmented control matching `WatchPartyLobbySheet`'s solid-white-thumb style.
public struct DonbyPanelSegmentedControl<T: Hashable & Identifiable>: View {
    public let options: [T]
    public let selection: T
    public let title: (T) -> String
    public let onSelect: (T) -> Void

    public init(
        options: [T],
        selection: T,
        title: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) {
        self.options = options
        self.selection = selection
        self.title = title
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                DonbyPanelSegmentButton(
                    title: title(option),
                    isSelected: option == selection,
                    action: { onSelect(option) }
                )
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: DonbyPanelTokens.controlRadius, style: .continuous)
                .fill(DonbyPanelTokens.controlTrackFill)
        )
    }
}

private struct DonbyPanelSegmentButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? DonbyPanelTokens.activeInkOnLight : .white.opacity(isHovered ? 0.92 : 0.65))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 8)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: DonbyPanelTokens.controlThumbRadius, style: .continuous)
                        .fill(isSelected ? Color.white : Color.white.opacity(isHovered ? 0.06 : 0.0))
                )
                .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.controlThumbRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Badges

public enum DonbyPanelBadgeStyle {
    case subtle
    case accent(Color)
    case monospaced
}

/// Compact borderless pill badge for protocols, track formats, episode codes, and status tags.
public struct DonbyPanelBadge: View {
    private let text: String
    private let style: DonbyPanelBadgeStyle

    public init(_ text: String, style: DonbyPanelBadgeStyle = .subtle) {
        self.text = text
        self.style = style
    }

    public var body: some View {
        let fontDesign: Font.Design = {
            switch style {
            case .monospaced: return .monospaced
            default: return .rounded
            }
        }()
        let fg: Color = {
            switch style {
            case .subtle, .monospaced: return .white.opacity(0.82)
            case .accent(let color): return color == .white ? DonbyPanelTokens.activeInkOnLight : .white
            }
        }()
        let fill: Color = {
            switch style {
            case .subtle, .monospaced: return Color.white.opacity(0.10)
            case .accent(let color): return color
            }
        }()

        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: fontDesign))
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(fill))
    }
}

// MARK: - Selectable Option Row

/// Canonical borderless selectable row for playlists, audio/subtitle tracks, and cast devices.
public struct DonbyPanelOptionRow<Leading: View, Trailing: View>: View {
    private let title: String
    private let subtitle: String?
    private let isSelected: Bool
    private let accentTint: Color
    private let isMonochrome: Bool
    private let action: () -> Void
    private let leading: Leading
    private let trailing: Trailing

    @State private var isHovered: Bool = false

    public init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        accentTint: Color = .white,
        isMonochrome: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.accentTint = accentTint
        self.isMonochrome = isMonochrome
        self.action = action
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let fill: Color = {
            if isSelected {
                return DonbyPanelTokens.selectedRowFill(accentTint: accentTint, isMonochrome: isMonochrome)
            }
            return isHovered ? DonbyPanelTokens.rowHoverFill : DonbyPanelTokens.rowIdleFill
        }()

        Button(action: action) {
            HStack(spacing: 10) {
                leading

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .white.opacity(isHovered ? 0.96 : 0.86))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(isSelected ? 0.64 : 0.48))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                trailing
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous)
                    .fill(fill)
            )
            .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

public extension DonbyPanelOptionRow where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        accentTint: Color = .white,
        isMonochrome: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isSelected: isSelected,
            accentTint: accentTint,
            isMonochrome: isMonochrome,
            action: action,
            leading: leading,
            trailing: { EmptyView() }
        )
    }
}

// MARK: - Action Buttons

public enum DonbyPanelButtonRole {
    case primary
    case secondary
    case ghost
}

/// Unified borderless capsule/pill action button matching `WatchPartyLobbySheet` buttons.
public struct DonbyPanelActionButton: View {
    private let title: String
    private let systemImage: String?
    private let role: DonbyPanelButtonRole
    private let accentTint: Color
    private let isMonochrome: Bool
    private let isLoading: Bool
    private let isDisabled: Bool
    private let fullWidth: Bool
    private let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        _ title: String,
        systemImage: String? = nil,
        role: DonbyPanelButtonRole = .secondary,
        accentTint: Color = .white,
        isMonochrome: Bool = true,
        isLoading: Bool = false,
        isDisabled: Bool = false,
        fullWidth: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.accentTint = accentTint
        self.isMonochrome = isMonochrome
        self.isLoading = isLoading
        self.isDisabled = isDisabled
        self.fullWidth = fullWidth
        self.action = action
    }

    public var body: some View {
        let effectiveDisabled = isDisabled || isLoading

        let foreground: Color = {
            if effectiveDisabled {
                return role == .primary && isMonochrome ? Color.black.opacity(0.42) : Color.white.opacity(0.38)
            }
            switch role {
            case .primary:
                return DonbyPanelTokens.activePillForeground(isMonochrome: isMonochrome)
            case .secondary:
                return .white.opacity(isHovered ? 1.0 : 0.90)
            case .ghost:
                return (isMonochrome ? Color.white : accentTint).opacity(isHovered ? 1.0 : 0.82)
            }
        }()

        let fill: Color = {
            if effectiveDisabled {
                return role == .primary && isMonochrome ? Color.white.opacity(0.30) : Color.white.opacity(0.05)
            }
            switch role {
            case .primary:
                return isMonochrome
                    ? Color.white.opacity(isHovered ? 0.92 : 1.0)
                    : accentTint.opacity(isHovered ? 0.92 : 1.0)
            case .secondary:
                return Color.white.opacity(isHovered ? 0.14 : 0.085)
            case .ghost:
                return Color.white.opacity(isHovered ? 0.13 : 0.075)
            }
        }()

        let isCompactGhost = (role == .ghost)

        Button(action: action) {
            HStack(spacing: 5) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(foreground)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: isCompactGhost ? 10 : 11.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: isCompactGhost ? 10.5 : 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, isCompactGhost ? 9 : 13)
            .padding(.vertical, isCompactGhost ? 4 : 8)
            .background(Capsule(style: .continuous).fill(fill))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(effectiveDisabled)
        .onHover { isHovered = $0 }
    }
}

/// Compact borderless circular icon button matching `WatchPartyLobbySheet`'s close button.
public struct DonbyPanelIconButton: View {
    private let systemImage: String
    private let helpText: String
    private let isSpinning: Bool
    private let isDisabled: Bool
    private let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        systemImage: String,
        help: String,
        isSpinning: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.helpText = help
        self.isSpinning = isSpinning
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.72))
                .rotationEffect(.degrees(isSpinning ? 360 : 0))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(isHovered ? 0.16 : 0.085)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(helpText)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Semantic Banner

public enum DonbyPanelBannerTone {
    case error
    case info
}

/// Unified borderless error or informational banner matching `WatchPartyLobbySheet`.
public struct DonbyPanelBanner: View {
    private let message: String
    private let tone: DonbyPanelBannerTone
    private let onDismiss: (() -> Void)?

    public init(
        _ message: String,
        tone: DonbyPanelBannerTone = .error,
        onDismiss: (() -> Void)? = nil
    ) {
        self.message = message
        self.tone = tone
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let iconName = tone == .error ? "exclamationmark.triangle.fill" : "info.circle.fill"
        let iconColor = tone == .error ? DonbyPanelTokens.semanticError : Color.white.opacity(0.75)
        let textColor = tone == .error ? DonbyPanelTokens.semanticError.opacity(0.95) : Color.white.opacity(0.90)
        let fillColor = tone == .error ? DonbyPanelTokens.semanticError.opacity(0.12) : Color.white.opacity(0.07)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(iconColor)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(textColor)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(textColor.opacity(0.80))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
        .background(
            RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous)
                .fill(fillColor)
        )
    }
}

// MARK: - Slider Row

/// Unified labeled slider row with monospaced readout and optional inline reset.
public struct DonbyPanelSliderRow: View {
    private let title: String
    private let valueText: String
    private let value: Binding<Double>
    private let range: ClosedRange<Double>
    private let step: Double
    private let accentTint: Color
    private let showReset: Bool
    private let onReset: (() -> Void)?
    private let onEditingChanged: (Bool) -> Void

    public init(
        title: String,
        valueText: String,
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        step: Double,
        accentTint: Color,
        showReset: Bool = false,
        onReset: (() -> Void)? = nil,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.title = title
        self.valueText = valueText
        self.value = value
        self.range = range
        self.step = step
        self.accentTint = accentTint
        self.showReset = showReset
        self.onReset = onReset
        self.onEditingChanged = onEditingChanged
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                if showReset, let onReset {
                    Button(action: onReset) {
                        Text(L10n.t("player.common.reset", "重置"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(accentTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            DonbySlider(
                value: value,
                in: range,
                step: step,
                isLightMode: false,
                accentColor: accentTint,
                onEditingChanged: onEditingChanged
            )
        }
    }
}

// MARK: - Detached-Hover Panel Menu Button

/// Borderless detached-hover macOS Menu selector for dark cinema panels.
/// Keeps visual chrome outside `Menu.label` to prevent AppKit NSMenu flicker and hit-test shrinkage.
public struct DonbyPanelMenuButton<MenuContent: View>: View {
    private let title: String
    private let systemImage: String?
    private let isHighlighted: Bool
    private let accentTint: Color
    private let isMonochrome: Bool
    private let fullWidth: Bool
    private let menuContent: MenuContent

    @State private var isHovered: Bool = false

    public init(
        title: String,
        systemImage: String? = nil,
        isHighlighted: Bool = false,
        accentTint: Color = .white,
        isMonochrome: Bool = true,
        fullWidth: Bool = true,
        @ViewBuilder menuContent: () -> MenuContent
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isHighlighted = isHighlighted
        self.accentTint = accentTint
        self.isMonochrome = isMonochrome
        self.fullWidth = fullWidth
        self.menuContent = menuContent()
    }

    public var body: some View {
        let fill: Color = {
            if isHighlighted {
                return DonbyPanelTokens.selectedRowFill(accentTint: accentTint, isMonochrome: isMonochrome)
            }
            return Color.white.opacity(isHovered ? 0.13 : 0.08)
        }()

        ZStack {
            HStack(spacing: 7) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isHighlighted ? accentTint : .white.opacity(0.65))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if fullWidth {
                    Spacer(minLength: 6)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(
                RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous)
                    .fill(fill)
            )
            .allowsHitTesting(false)
        }
        .overlay {
            Menu {
                menuContent
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: DonbyPanelTokens.rowRadius, style: .continuous))
        }
        .onHover { isHovered = $0 }
    }
}
