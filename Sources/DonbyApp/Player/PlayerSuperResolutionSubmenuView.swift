import SwiftUI
import DonbyCore
import DonbyMetalRenderer

/// Compact callback/capability context passed from `PlayerView` through the bottom HUD bar
/// into `PlayerDecoderCircleMenu` and `PlayerSuperResolutionSubmenuView`.
struct PlayerSuperResolutionControlContext {
    let metalFXCapable: Bool
    let anime4KCapable: Bool
    let onSelectEngine: (PlayerSuperResolutionEngine) -> Void
    let onSelectAnime4KPreset: (PlayerAnime4KPreset) -> Void
}

/// Pure, testable view model capturing all hardware/power-budget capability states
/// for the Super Resolution decoder submenu.
struct PlayerSuperResolutionMenuState: Equatable {
    enum PresentationKind: Equatable {
        /// Both MetalFX and Anime4K are supported on this device/power state.
        case readyAll
        /// MetalFX is unsupported on this device, while Anime4K compute shaders remain usable.
        case metalFXUnsupportedAnime4KOnly
        /// Neither engine is supported (unsupported device or thermal/power budget throttle).
        case unsupportedAll
    }

    struct EngineItem: Equatable, Identifiable {
        let id: String
        let engine: PlayerSuperResolutionEngine
        let title: String
        let isSelected: Bool
        let isDisabled: Bool
    }

    struct Anime4KPresetItem: Equatable, Identifiable {
        let id: String
        let preset: PlayerAnime4KPreset
        let title: String
        let isSelected: Bool
        let isDisabled: Bool
    }

    let kind: PresentationKind
    let menuTitle: String
    let topStatusBanner: String?
    let effectiveEngine: PlayerSuperResolutionEngine
    let engineItems: [EngineItem]
    let anime4KPresetSectionTitle: String
    let anime4KPresetItems: [Anime4KPresetItem]

    init(
        colorPipelineState: PlayerColorPipelineState,
        metalFXCapable: Bool,
        anime4KCapable: Bool
    ) {
        let anyCapable = metalFXCapable || anime4KCapable
        let resolvedEngine: PlayerSuperResolutionEngine
        switch colorPipelineState.superResolutionEngine {
        case .off:
            resolvedEngine = .off
        case .metalFX:
            resolvedEngine = metalFXCapable ? .metalFX : .off
        case .anime4K:
            resolvedEngine = anime4KCapable ? .anime4K : .off
        }
        self.effectiveEngine = resolvedEngine

        if !anyCapable {
            self.kind = .unsupportedAll
        } else if !metalFXCapable && anime4KCapable {
            self.kind = .metalFXUnsupportedAnime4KOnly
        } else {
            self.kind = .readyAll
        }

        let titlePrefix = L10n.t("player.superResolution.title", "超分")
        let summaryText: String
        if !anyCapable {
            summaryText = PlayerSuperResolutionEngine.off.displayTitle
        } else {
            summaryText = colorPipelineState.superResolutionMenuSummary(
                metalFXCapable: metalFXCapable,
                anime4KCapable: anime4KCapable
            )
        }
        self.menuTitle = "\(titlePrefix) (\(summaryText))"

        switch self.kind {
        case .unsupportedAll:
            self.topStatusBanner = L10n.t(
                "player.superResolution.unavailable",
                "当前设备或功耗状态不支持超分"
            )
        case .metalFXUnsupportedAnime4KOnly:
            self.topStatusBanner = L10n.t(
                "player.superResolution.status.metalFXUnsupported",
                "当前设备不支持 MetalFX，可使用 Anime4K"
            )
        case .readyAll:
            self.topStatusBanner = nil
        }

        let metalFXTitle = metalFXCapable
            ? L10n.t("player.superResolution.engine.metalFX", "Apple MetalFX")
            : L10n.t("player.superResolution.engine.metalFXUnsupported", "Apple MetalFX (不支持)")
        let anime4KTitle = anime4KCapable
            ? L10n.t("player.superResolution.engine.anime4K", "Anime4K")
            : L10n.t("player.superResolution.engine.anime4KUnsupported", "Anime4K (不支持)")

        // Fixed engine order: Off -> Apple MetalFX -> Anime4K.
        self.engineItems = [
            EngineItem(
                id: "off",
                engine: .off,
                title: PlayerSuperResolutionEngine.off.displayTitle,
                isSelected: resolvedEngine == .off,
                isDisabled: !anyCapable
            ),
            EngineItem(
                id: "metalFX",
                engine: .metalFX,
                title: metalFXTitle,
                isSelected: resolvedEngine == .metalFX,
                isDisabled: !metalFXCapable
            ),
            EngineItem(
                id: "anime4K",
                engine: .anime4K,
                title: anime4KTitle,
                isSelected: resolvedEngine == .anime4K,
                isDisabled: !anime4KCapable
            )
        ]

        self.anime4KPresetSectionTitle = L10n.t("player.superResolution.anime4K.presetSection", "Anime4K 模式")

        let presetDisabled = !anime4KCapable || resolvedEngine != .anime4K
        self.anime4KPresetItems = [
            Anime4KPresetItem(
                id: "modeA",
                preset: .modeA,
                title: PlayerAnime4KPreset.modeA.displayTitle,
                isSelected: colorPipelineState.anime4KPreset == .modeA,
                isDisabled: presetDisabled
            ),
            Anime4KPresetItem(
                id: "modeB",
                preset: .modeB,
                title: PlayerAnime4KPreset.modeB.displayTitle,
                isSelected: colorPipelineState.anime4KPreset == .modeB,
                isDisabled: presetDisabled
            ),
            Anime4KPresetItem(
                id: "modeC",
                preset: .modeC,
                title: PlayerAnime4KPreset.modeC.displayTitle,
                isSelected: colorPipelineState.anime4KPreset == .modeC,
                isDisabled: presetDisabled
            )
        ]
    }
}

/// Super Resolution submenu rendered inside `PlayerDecoderCircleMenu`.
struct PlayerSuperResolutionSubmenuView: View {
    let colorPipelineState: PlayerColorPipelineState
    let context: PlayerSuperResolutionControlContext

    var body: some View {
        let menuState = PlayerSuperResolutionMenuState(
            colorPipelineState: colorPipelineState,
            metalFXCapable: context.metalFXCapable,
            anime4KCapable: context.anime4KCapable
        )

        Menu(menuState.menuTitle) {
            if let banner = menuState.topStatusBanner {
                Text(banner)
                Divider()
            }

            ForEach(menuState.engineItems) { item in
                menuToggleItem(item.title, isSelected: item.isSelected) {
                    context.onSelectEngine(item.engine)
                }
                .disabled(item.isDisabled)
            }

            Divider()

            Section(menuState.anime4KPresetSectionTitle) {
                ForEach(menuState.anime4KPresetItems) { presetItem in
                    menuToggleItem(presetItem.title, isSelected: presetItem.isSelected) {
                        context.onSelectAnime4KPreset(presetItem.preset)
                    }
                    .disabled(presetItem.isDisabled)
                }
            }
        }
    }

    private func menuToggleItem(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { isSelected },
                set: { _ in action() }
            )
        )
    }
}

extension PlayerView {
    var metalFXCapable: Bool {
        PerfBudgetGate.allowsSuperResolution() && DKSuperResolutionCapability.isDefaultDeviceMetalFXSupported()
    }

    var anime4KCapable: Bool {
        PerfBudgetGate.allowsSuperResolution() && DKSuperResolutionCapability.isDefaultDeviceAnime4KSupported()
    }

    var superResolutionSummaryText: String {
        guard metalFXCapable || anime4KCapable else { return PlayerSuperResolutionEngine.off.displayTitle }
        return colorPipelineState.superResolutionMenuSummary(
            metalFXCapable: metalFXCapable,
            anime4KCapable: anime4KCapable
        )
    }

    var superResolutionControlContext: PlayerSuperResolutionControlContext {
        PlayerSuperResolutionControlContext(
            metalFXCapable: metalFXCapable,
            anime4KCapable: anime4KCapable,
            onSelectEngine: { selectSuperResolutionEngine($0) },
            onSelectAnime4KPreset: { selectAnime4KPreset($0) }
        )
    }

    var metalSuperResolutionMode: DKSuperResolutionMode {
        switch colorPipelineState.superResolutionEngine {
        case .off:
            return .off
        case .metalFX:
            return metalFXCapable ? .metalFX : .off
        case .anime4K:
            return anime4KCapable ? .anime4K : .off
        }
    }

    var metalAnime4KPreset: DKAnime4KPreset {
        switch colorPipelineState.anime4KPreset {
        case .modeA: return .modeA
        case .modeB: return .modeB
        case .modeC: return .modeC
        }
    }

    func selectSuperResolutionEngine(_ engine: PlayerSuperResolutionEngine) {
        guard metalFXCapable || anime4KCapable else {
            colorPipelineState.superResolutionEngine = .off
            return
        }
        switch engine {
        case .off:
            colorPipelineState.superResolutionEngine = .off
        case .metalFX:
            guard metalFXCapable else { return }
            colorPipelineState.superResolutionEngine = .metalFX
        case .anime4K:
            guard anime4KCapable else { return }
            colorPipelineState.superResolutionEngine = .anime4K
        }
    }

    func selectAnime4KPreset(_ preset: PlayerAnime4KPreset) {
        guard anime4KCapable, colorPipelineState.superResolutionEngine == .anime4K else { return }
        colorPipelineState.anime4KPreset = preset
    }
}
