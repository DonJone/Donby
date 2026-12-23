import SwiftUI
import Combine
import DonbyCore

// MARK: - Removable Seasonal / Festive UI Overlay Seam (Zero Module-Specific Coupling)

/// Optional frontend visual theme plugin contract (e.g. seasonal Christmas overlay).
/// Core Donby views interact exclusively through `DonbySeasonalOverlayCenter` and the slot views below.
/// Removing `Sources/DonbyApp/Modules/Christmas` and building with `DONBY_NO_CHRISTMAS=1` leaves
/// zero dead UI, zero timers, and zero runtime overhead.
@MainActor
public protocol DonbySeasonalOverlayPlugin: AnyObject {
    var moduleIdentifier: String { get }
    var isEnabled: Bool { get }

    /// Full-window non-hit-testing visual overlay (snowfall, edge drifts, garland, flyby effects).
    func makeWindowOverlay() -> AnyView

    /// Optional compact festive card mounted near the bottom of the main sidebar.
    func makeSidebarCard() -> AnyView

    /// Optional compact festive emblem mounted in the sidebar header area (clear of traffic lights).
    func makeSidebarHeaderBadge() -> AnyView

    /// Optional top-edge snow cap mounted inside the Home Hero Carousel poster card.
    func makeHeroSnowCap(cornerRadius: CGFloat) -> AnyView

    /// Optional management card rendered inside `SettingsView -> General`.
    func makeSettingsCard() -> AnyView
}

@MainActor
public final class DonbySeasonalOverlayCenter: ObservableObject {
    public static let shared = DonbySeasonalOverlayCenter()

    public private(set) var plugin: (any DonbySeasonalOverlayPlugin)?

    private init() {}

    public func register(_ plugin: any DonbySeasonalOverlayPlugin) {
        self.plugin = plugin
        objectWillChange.send()
    }

    public func unregister() {
        self.plugin = nil
        objectWillChange.send()
    }

    public var isAvailable: Bool {
        plugin != nil
    }

    public var isEnabled: Bool {
        plugin?.isEnabled ?? false
    }
}

// MARK: - Core View Slot Wrappers (Render EmptyView When No Seasonal Plugin Is Compiled In)

private struct DonbySeasonalWindowOverlayModifier: ViewModifier {
    @ObservedObject private var seasonalCenter = DonbySeasonalOverlayCenter.shared

    func body(content: Content) -> some View {
        content
            .overlay {
                if let plugin = seasonalCenter.plugin {
                    plugin.makeWindowOverlay()
                        .ignoresSafeArea(.container, edges: .top)
                        .allowsHitTesting(false)
                }
            }
    }
}

public extension View {
    /// Attaches the registered seasonal visual overlay (if compiled in) as a non-blocking layer.
    func donbySeasonalWindowOverlay() -> some View {
        modifier(DonbySeasonalWindowOverlayModifier())
    }
}

public struct DonbySeasonalSidebarSlot: View {
    @ObservedObject private var seasonalCenter = DonbySeasonalOverlayCenter.shared

    public init() {}

    public var body: some View {
        if let plugin = seasonalCenter.plugin {
            plugin.makeSidebarCard()
        }
    }
}

public struct DonbySeasonalSidebarHeaderBadgeSlot: View {
    @ObservedObject private var seasonalCenter = DonbySeasonalOverlayCenter.shared

    public init() {}

    public var body: some View {
        if let plugin = seasonalCenter.plugin {
            plugin.makeSidebarHeaderBadge()
        }
    }
}

public struct DonbySeasonalHeroSnowCapSlot: View {
    @ObservedObject private var seasonalCenter = DonbySeasonalOverlayCenter.shared
    public let cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = 18) {
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        if let plugin = seasonalCenter.plugin {
            plugin.makeHeroSnowCap(cornerRadius: cornerRadius)
                .allowsHitTesting(false)
        }
    }
}

public struct DonbySeasonalSettingsCard: View {
    @ObservedObject private var seasonalCenter = DonbySeasonalOverlayCenter.shared

    public init() {}

    public var body: some View {
        if let plugin = seasonalCenter.plugin {
            plugin.makeSettingsCard()
        }
    }
}
