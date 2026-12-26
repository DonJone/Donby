import SwiftUI
import DonbyCore

/// Compact callback/capability context passed from `PlayerView` through the bottom HUD bar
/// into `PlayerDecoderCircleMenu` and `PlayerSuperFrameSubmenuView`.
struct PlayerSuperFrameControlContext {
    let superFrameCapable: Bool
    let aiSuperFrameCapable: Bool
    let rifeModelState: RIFEModelDownloadState
    let onSelectEngine: (PlayerSuperFrameEngine) -> Void
    let onSelectTargetFPS: (PlayerSuperFrameTargetFPS) -> Void
    let onCancelModelDownload: () -> Void
}

/// Pure, testable view model capturing all 4 hardware/download states (plus the
/// all-super-frame-unsupported fallback state) for the Super Frame decoder submenu.
struct PlayerSuperFrameMenuState: Equatable {
    enum PresentationKind: Equatable {
        /// State 1: AI-capable hardware, RIFE model not yet downloaded (or previous download failed).
        case aiNeedDownload
        /// State 2: AI-capable hardware, RIFE model downloading or verifying in background.
        case aiDownloading
        /// State 3: AI-capable hardware, RIFE model ready on disk.
        case aiReady
        /// State 4: Optical-flow-capable hardware that does not support AI RIFE.
        case aiUnsupportedOpticalOnly
        /// State 5: Hardware or power budget does not support Super Frame at all.
        case unsupportedAll
    }

    struct EngineItem: Equatable, Identifiable {
        let id: String
        let engine: PlayerSuperFrameEngine
        let title: String
        let isSelected: Bool
        let isDisabled: Bool
    }

    struct TargetFPSItem: Equatable, Identifiable {
        let id: String
        let targetFPS: PlayerSuperFrameTargetFPS
        let title: String
        let isSelected: Bool
        let isDisabled: Bool
    }

    let kind: PresentationKind
    let menuTitle: String
    let topStatusBanner: String?
    let effectiveEngine: PlayerSuperFrameEngine
    let engineItems: [EngineItem]
    let showCancelDownloadButton: Bool
    let cancelDownloadTitle: String
    let targetFPSSectionTitle: String
    let targetFPSItems: [TargetFPSItem]

    init(
        colorPipelineState: PlayerColorPipelineState,
        superFrameCapable: Bool,
        aiSuperFrameCapable: Bool,
        rifeModelState: RIFEModelDownloadState
    ) {
        let effectiveAI = superFrameCapable && aiSuperFrameCapable
        let resolvedEngine: PlayerSuperFrameEngine
        if !superFrameCapable {
            resolvedEngine = .off
        } else if !effectiveAI && colorPipelineState.superFrameEngine == .aiRIFE {
            resolvedEngine = .opticalFlow
        } else {
            resolvedEngine = colorPipelineState.superFrameEngine
        }
        self.effectiveEngine = resolvedEngine

        if !superFrameCapable {
            self.kind = .unsupportedAll
        } else if !effectiveAI {
            self.kind = .aiUnsupportedOpticalOnly
        } else if rifeModelState.isReady {
            self.kind = .aiReady
        } else if rifeModelState.isDownloading {
            self.kind = .aiDownloading
        } else {
            self.kind = .aiNeedDownload
        }

        let titlePrefix = L10n.t("player.superFrame.title", "超帧")
        let summaryText: String
        if !superFrameCapable {
            summaryText = PlayerSuperFrameEngine.off.displayTitle
        } else {
            summaryText = colorPipelineState.superFrameMenuSummary(
                aiModelReady: rifeModelState.isReady,
                aiCapable: effectiveAI
            )
        }
        self.menuTitle = "\(titlePrefix) (\(summaryText))"

        switch self.kind {
        case .unsupportedAll:
            self.topStatusBanner = L10n.t("player.superFrame.unavailable", "当前设备不支持超帧")
        case .aiUnsupportedOpticalOnly:
            self.topStatusBanner = L10n.t(
                "player.superFrame.status.aiUnsupportedAutoOptical",
                "当前设备不支持 AI，自动使用光流"
            )
        case .aiDownloading:
            if case .verifying = rifeModelState {
                self.topStatusBanner = L10n.t(
                    "player.superFrame.status.verifying",
                    "AI 模型校验中 (当前暂用光流)"
                )
            } else {
                self.topStatusBanner = L10n.f(
                    "player.superFrame.status.downloading",
                    "AI 模型下载中 (%d%% · 当前暂用光流)",
                    rifeModelState.progressPercent
                )
            }
        case .aiNeedDownload:
            if case .failed = rifeModelState {
                self.topStatusBanner = L10n.t(
                    "player.superFrame.status.downloadFailed",
                    "AI 模型下载失败 (当前暂用光流)"
                )
            } else {
                self.topStatusBanner = nil
            }
        case .aiReady:
            self.topStatusBanner = nil
        }

        let aiItemTitle: String
        switch self.kind {
        case .unsupportedAll, .aiUnsupportedOpticalOnly:
            aiItemTitle = L10n.t("player.superFrame.engine.aiUnsupported", "AI 超帧 (不支持)")
        case .aiNeedDownload:
            aiItemTitle = L10n.t("player.superFrame.engine.aiNeedDownload", "AI 超帧 (需下载模型...)")
        case .aiDownloading, .aiReady:
            aiItemTitle = L10n.t("player.superFrame.engine.aiRIFE", "AI 超帧 (RIFE)")
        }

        // Fixed engine order: Off -> AI Super Frame -> Optical Flow Super Frame.
        self.engineItems = [
            EngineItem(
                id: "off",
                engine: .off,
                title: PlayerSuperFrameEngine.off.displayTitle,
                isSelected: resolvedEngine == .off,
                isDisabled: !superFrameCapable
            ),
            EngineItem(
                id: "aiRIFE",
                engine: .aiRIFE,
                title: aiItemTitle,
                isSelected: resolvedEngine == .aiRIFE,
                isDisabled: !effectiveAI
            ),
            EngineItem(
                id: "opticalFlow",
                engine: .opticalFlow,
                title: L10n.t("player.superFrame.engine.opticalFlow", "光流超帧"),
                isSelected: resolvedEngine == .opticalFlow,
                isDisabled: !superFrameCapable
            )
        ]

        self.showCancelDownloadButton = self.kind == .aiDownloading
        self.cancelDownloadTitle = "    " + L10n.t("player.superFrame.action.cancelDownload", "取消模型下载")
        self.targetFPSSectionTitle = L10n.t("player.superFrame.targetFPS", "目标帧率")

        let fpsDisabled = !superFrameCapable || resolvedEngine == .off
        self.targetFPSItems = [
            TargetFPSItem(
                id: "fps60",
                targetFPS: .fps60,
                title: PlayerSuperFrameTargetFPS.fps60.displayTitle,
                isSelected: colorPipelineState.superFrameTargetFPS == .fps60,
                isDisabled: fpsDisabled
            ),
            TargetFPSItem(
                id: "fps120",
                targetFPS: .fps120,
                title: PlayerSuperFrameTargetFPS.fps120.displayTitle,
                isSelected: colorPipelineState.superFrameTargetFPS == .fps120,
                isDisabled: fpsDisabled
            )
        ]
    }
}

/// 4-state (+ unsupported fallback) Super Frame submenu rendered inside `PlayerDecoderCircleMenu`.
struct PlayerSuperFrameSubmenuView: View {
    let colorPipelineState: PlayerColorPipelineState
    let context: PlayerSuperFrameControlContext

    var body: some View {
        let menuState = PlayerSuperFrameMenuState(
            colorPipelineState: colorPipelineState,
            superFrameCapable: context.superFrameCapable,
            aiSuperFrameCapable: context.aiSuperFrameCapable,
            rifeModelState: context.rifeModelState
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

                if item.engine == .aiRIFE && menuState.showCancelDownloadButton {
                    Button(menuState.cancelDownloadTitle) {
                        context.onCancelModelDownload()
                    }
                }
            }

            Divider()

            Section(menuState.targetFPSSectionTitle) {
                ForEach(menuState.targetFPSItems) { fpsItem in
                    menuToggleItem(fpsItem.title, isSelected: fpsItem.isSelected) {
                        context.onSelectTargetFPS(fpsItem.targetFPS)
                    }
                    .disabled(fpsItem.isDisabled)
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
    var superFrameSummaryText: String {
        guard superFrameCapable else { return PlayerSuperFrameEngine.off.displayTitle }
        return colorPipelineState.superFrameMenuSummary(
            aiModelReady: rifeModelManager.state.isReady,
            aiCapable: aiSuperFrameCapable
        )
    }

    var superFrameControlContext: PlayerSuperFrameControlContext {
        PlayerSuperFrameControlContext(
            superFrameCapable: superFrameCapable,
            aiSuperFrameCapable: aiSuperFrameCapable,
            rifeModelState: rifeModelManager.state,
            onSelectEngine: { selectSuperFrameEngine($0) },
            onSelectTargetFPS: { selectSuperFrameTargetFPS($0) },
            onCancelModelDownload: { cancelRIFEModelDownload() }
        )
    }

    func selectSuperFrameEngine(_ engine: PlayerSuperFrameEngine) {
        guard superFrameCapable else {
            colorPipelineState.superFrameEngine = .off
            return
        }
        switch engine {
        case .aiRIFE:
            if !aiSuperFrameCapable {
                colorPipelineState.superFrameEngine = .opticalFlow
                return
            }
            if !rifeModelManager.state.isReady {
                if colorPipelineState.superFrameEngine != .aiRIFE {
                    previousSuperFrameEngineBeforeDownload = colorPipelineState.superFrameEngine
                }
                colorPipelineState.superFrameEngine = .aiRIFE
                rifeModelManager.startDownloadIfNeeded()
            } else {
                colorPipelineState.superFrameEngine = .aiRIFE
            }
        case .opticalFlow:
            colorPipelineState.superFrameEngine = .opticalFlow
        case .off:
            colorPipelineState.superFrameEngine = .off
        }
    }

    func selectSuperFrameTargetFPS(_ targetFPS: PlayerSuperFrameTargetFPS) {
        guard superFrameCapable, colorPipelineState.superFrameEngine != .off else { return }
        colorPipelineState.superFrameTargetFPS = targetFPS
    }

    func cancelRIFEModelDownload() {
        rifeModelManager.cancelDownload()
        if colorPipelineState.superFrameEngine == .aiRIFE {
            colorPipelineState.superFrameEngine = previousSuperFrameEngineBeforeDownload
        }
    }
}
