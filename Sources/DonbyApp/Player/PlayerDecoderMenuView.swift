import SwiftUI
import DonbyCore
import DonbyKernelC

private struct PlayerDecoderCircleVisual: View {
    let accentColor: Color
    let isColorModified: Bool
    let hoverBox: DonbyMenuHoverBox
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    PlayerHUDMenuChrome.fillColor(
                        isHovered: isHovered,
                        isHighlighted: isColorModified,
                        accentColor: accentColor
                    )
                )
            Circle()
                .strokeBorder(
                    PlayerHUDMenuChrome.strokeColor(
                        isHovered: isHovered,
                        isHighlighted: isColorModified,
                        accentColor: accentColor
                    ),
                    lineWidth: PlayerHUDMenuChrome.strokeWidth(isHovered: isHovered, isHighlighted: isColorModified)
                )
            Image(systemName: "display")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(
                    PlayerHUDMenuChrome.foregroundColor(
                        isHovered: isHovered,
                        isHighlighted: isColorModified,
                        accentColor: accentColor
                    )
                )
        }
        .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isColorModified)
        .onAppear {
            hoverBox.onHoverChange = { isHovered = $0 }
            isHovered = hoverBox.isHovered
        }
    }
}

struct PlayerDecoderCircleMenu: View {
    @ObservedObject var statsStore: PlayerMediaStatsStore
    let currentItem: EmbyItem
    let enableHardwareDecode: Bool
    let activeLineName: String
    let accentColor: Color
    @Binding var colorPipelineState: PlayerColorPipelineState
    let superFrameContext: PlayerSuperFrameControlContext
    let superResolutionContext: PlayerSuperResolutionControlContext
    let onToggleHardwareDecode: () -> Void
    let onSwitchLine: () -> Void
    let onOpenMediaInfo: () -> Void
    @Binding var showDetailedStatsHUD: Bool
    @State private var hoverBox = DonbyMenuHoverBox()

    var body: some View {
        let stats = statsStore.kernelStats
        let isColorModified = !colorPipelineState.isDefault
        let tooltip = isColorModified
            ? L10n.f("player.decoder_menu.title_with_color", "解码与显示信息 · 色彩管理: %@", String(describing: colorPipelineState.drawerSummary))
            : L10n.t("player.decoder_menu.title", "解码与显示信息")

        ZStack {
            PlayerDecoderCircleVisual(
                accentColor: accentColor,
                isColorModified: isColorModified,
                hoverBox: hoverBox
            )
            .allowsHitTesting(false)

            Menu {
                Section(L10n.t("player.decoder_menu.media_info", "媒体信息")) {
                    Text(L10n.f("player.decoder_menu.decode", "解码: %@", stats.is_hw_accelerated ? L10n.t("player.decoder.hardware", "硬件解码") : L10n.t("player.decoder.software", "软件解码")))
                    Text(L10n.f("player.decoder_menu.dynamic_range", "动态范围: %@", stats.is_dolby_vision ? "Dolby Vision" : (stats.is_hdr ? "HDR10" : "SDR")))
                    Text(L10n.f("player.decoder_menu.resolution", "分辨率: %@", String(describing: PlayerMediaSpecFormatter.resolutionString(stats: stats, currentItem: currentItem))))
                    Text(L10n.f("player.decoder_menu.frame_rate", "帧率: %@", String(describing: PlayerMediaSpecFormatter.fpsString(stats: stats))))
                    if let br = PlayerMediaSpecFormatter.bitrateString(stats: stats, currentItem: currentItem) {
                        Text(L10n.f("player.decoder_menu.bitrate", "码率: %@", String(describing: br)))
                    }
                    Toggle(
                        L10n.t("player.statsHud.toggle", "详细统计信息 HUD (I)"),
                        isOn: $showDetailedStatsHUD
                    )
                }
                Divider()
                Section(L10n.t("player.decoder_menu.decode_and_line", "解码与线路")) {
                    Button(enableHardwareDecode ? L10n.t("player.decoder_menu.use_software", "切换为软件解码") : L10n.t("player.decoder_menu.use_hardware", "启用硬件解码")) {
                        onToggleHardwareDecode()
                    }
                    Button(L10n.f("player.decoder_menu.switch_line", "切换播放线路 (%@)...", String(describing: activeLineName))) {
                        onSwitchLine()
                    }
                }
                Divider()
                Section(L10n.t("player.media_info.color_management", "色彩管理")) {
                    dynamicRangeSubmenu(stats: stats)
                    dynamicRangeBoostSubmenu
                    superFrameSubmenu
                    superResolutionSubmenu
                    colorModeSubmenu
                    textureSubmenu
                    if isColorModified {
                        Button(L10n.t("player.decoder_menu.reset_color", "恢复默认色彩")) {
                            colorPipelineState.resetToDefault()
                        }
                    }
                }
                Divider()
                Button(L10n.t("player.decoder_menu.view_details", "查看详细流媒体参数...")) {
                    onOpenMediaInfo()
                }
            } label: {
                Color.clear
                    .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
            .contentShape(Circle())
            .onHover { hoverBox.setHovered($0) }
        }
        .frame(width: PlayerHUDMenuChrome.diameter, height: PlayerHUDMenuChrome.diameter)
        .help(tooltip)
    }

    @ViewBuilder
    private func dynamicRangeSubmenu(stats: DKRuntimeStats) -> some View {
        Menu(L10n.f("player.decoder_menu.dynamic_range_menu", "动态范围 (%@)", String(describing: colorPipelineState.dynamicRange.displayTitle))) {
            ForEach(PlayerDynamicRangeTarget.allCases) { target in
                let isAvailable = PlayerColorPipelineState.isDynamicRangeTargetAvailable(
                    target,
                    isDolbyVision: stats.is_dolby_vision,
                    isHDR: stats.is_hdr
                )
                menuSelectionItem(
                    target.displayTitle,
                    isSelected: colorPipelineState.dynamicRange == target
                ) {
                    colorPipelineState.dynamicRange = target
                }
                .disabled(!isAvailable)
            }
        }
    }

    @ViewBuilder
    private var dynamicRangeBoostSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.dynamic_range_boost_menu", "动态范围提升 (%@)", String(describing: colorPipelineState.dynamicRangeBoost.displayTitle))) {
            ForEach(PlayerDynamicRangeBoost.allCases) { level in
                menuSelectionItem(
                    level.displayTitle,
                    isSelected: colorPipelineState.dynamicRangeBoost == level
                ) {
                    colorPipelineState.dynamicRangeBoost = level
                }
            }
        }
    }

    @ViewBuilder
    private var superFrameSubmenu: some View {
        PlayerSuperFrameSubmenuView(
            colorPipelineState: colorPipelineState,
            context: superFrameContext
        )
    }

    @ViewBuilder
    private var superResolutionSubmenu: some View {
        PlayerSuperResolutionSubmenuView(
            colorPipelineState: colorPipelineState,
            context: superResolutionContext
        )
    }

    @ViewBuilder
    private var colorModeSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.color_mode_menu", "色彩模式 (%@)", String(describing: colorPipelineState.colorMode.displayTitle))) {
            menuSelectionItem(
                PlayerColorMode.original.displayTitle,
                isSelected: colorPipelineState.colorMode == .original
            ) {
                colorPipelineState.colorMode = .original
            }
            Divider()
            ForEach(PlayerColorMode.vividColorModes) { mode in
                menuSelectionItem(
                    mode.displayTitle,
                    isSelected: colorPipelineState.colorMode == mode
                ) {
                    colorPipelineState.colorMode = mode
                }
            }
            Divider()
            ForEach(PlayerColorMode.monochromeModes) { mode in
                menuSelectionItem(
                    mode.displayTitle,
                    isSelected: colorPipelineState.colorMode == mode
                ) {
                    colorPipelineState.colorMode = mode
                }
            }
        }
    }

    @ViewBuilder
    private var textureSubmenu: some View {
        Menu(L10n.f("player.decoder_menu.texture_menu", "画面纹理 (%@)", String(describing: colorPipelineState.textureMenuValueTitle))) {
            ForEach(PlayerTextureMode.allCases) { mode in
                menuSelectionItem(
                    mode.displayTitle,
                    isSelected: colorPipelineState.textureMode == mode
                ) {
                    colorPipelineState.textureMode = mode
                }
            }
            Divider()
            Section(L10n.t("player.decoder_menu.texture_strength", "纹理强度")) {
                ForEach(PlayerTextureStrength.allCases) { strength in
                    menuSelectionItem(
                        strength.displayTitle,
                        isSelected: colorPipelineState.textureStrength == strength
                    ) {
                        colorPipelineState.textureStrength = strength
                    }
                    .disabled(colorPipelineState.textureMode == .off)
                }
            }
        }
    }

    private func menuSelectionItem(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { isSelected },
                set: { _ in action() }
            )
        )
    }
}
