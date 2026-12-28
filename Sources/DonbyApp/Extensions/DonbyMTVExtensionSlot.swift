import SwiftUI
import Combine
import DonbyCore

// MARK: - Removable MTV Extension UI Slot Seam (Zero Module-Specific Coupling)

/// Optional MTV UI plugin contract.
/// Core Donby views interact exclusively through `DonbyMTVExtensionCenter` and the slot views below.
/// Removing `Sources/DonbyMTVModule` + `Sources/DonbyApp/Modules/MTV` and building with `DONBY_NO_MTV=1`
/// leaves zero dead UI, zero timers, and zero runtime overhead.
@MainActor
public protocol DonbyMTVUIExtensionPlugin: AnyObject {
    var moduleIdentifier: String { get }
    var isEnabled: Bool { get }
    var isAggregateServersEnabled: Bool { get }

    func setEnabled(_ enabled: Bool)
    func setAggregateServersEnabled(_ enabled: Bool)

    func makeSidebarItem(isSelected: Bool, onSelect: @escaping () -> Void) -> AnyView
    func makeMainView() -> AnyView
    func makeSettingsCard() -> AnyView
    func wrapRootSheets(_ content: AnyView) -> AnyView
    func makePlayerCompanion(
        server: EmbyServerConfig,
        appState: AppState,
        notifyHost: @escaping () -> Void
    ) -> (any DonbyPlayerCompanion)?
}

@MainActor
public final class DonbyMTVExtensionCenter: ObservableObject {
    public static let shared = DonbyMTVExtensionCenter()

    public private(set) var plugin: (any DonbyMTVUIExtensionPlugin)?
    @Published public var isPresentingMTVHome: Bool = false

    private init() {}

    public func register(_ plugin: any DonbyMTVUIExtensionPlugin) {
        self.plugin = plugin
        if !plugin.isEnabled {
            isPresentingMTVHome = false
        }
        objectWillChange.send()
    }

    public func unregister() {
        self.plugin = nil
        self.isPresentingMTVHome = false
        objectWillChange.send()
    }

    public func notifyStateChanged() {
        if plugin?.isEnabled != true {
            isPresentingMTVHome = false
        }
        objectWillChange.send()
    }

    public var isAvailable: Bool {
        plugin != nil
    }

    public var isEnabled: Bool {
        plugin?.isEnabled ?? false
    }
}

// MARK: - Core View Slot Wrappers (Render EmptyView When MTV Module Is Disabled Or Compiled Out)

public struct DonbyMTVSidebarSlot: View {
    @ObservedObject private var mtvCenter = DonbyMTVExtensionCenter.shared
    private let onSelect: () -> Void

    public init(onSelect: @escaping () -> Void) {
        self.onSelect = onSelect
    }

    public var body: some View {
        if let plugin = mtvCenter.plugin, plugin.isEnabled {
            plugin.makeSidebarItem(isSelected: mtvCenter.isPresentingMTVHome, onSelect: onSelect)
        }
    }
}

public struct DonbyMTVMainViewSlot: View {
    @ObservedObject private var mtvCenter = DonbyMTVExtensionCenter.shared

    public init() {}

    public var body: some View {
        if let plugin = mtvCenter.plugin, plugin.isEnabled {
            plugin.makeMainView()
        }
    }
}

public struct DonbyMTVSettingsCardSlot: View {
    @ObservedObject private var mtvCenter = DonbyMTVExtensionCenter.shared

    public init() {}

    public var body: some View {
        if let plugin = mtvCenter.plugin {
            plugin.makeSettingsCard()
        }
    }
}

private struct DonbyMTVRootSheetsModifier: ViewModifier {
    @ObservedObject private var mtvCenter = DonbyMTVExtensionCenter.shared

    func body(content: Content) -> some View {
        content
            .background {
                if let plugin = mtvCenter.plugin {
                    plugin.wrapRootSheets(AnyView(Color.clear.allowsHitTesting(false)))
                }
            }
    }
}

public extension View {
    func donbyMTVRootSheets() -> some View {
        modifier(DonbyMTVRootSheetsModifier())
    }
}
