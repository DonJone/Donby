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
                    isColorModified
                        ? accentColor.opacity(isHovered ? 0.28 : 0.16)
                        : Color.white.opacity(isHovered ? 0.18 : 0.0)
                )
            Circle()
                .strokeBorder(
                    isColorModified
                        ? accentColor.opacity(isHovered ? 1.0 : 0.92)
                        : Color.white.opacity(isHovered ? 0.95 : 0.72),
                    lineWidth: isColorModified ? 1.3 : 1.15
                )
            Text("D")
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundStyle(
                    isColorModified
                        ? accentColor
                        : Color.white.opacity(isHovered ? 1.0 : 0.92)
                )
        }
        .frame(width: 26, height: 26)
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
    let onToggleHardwareDecode: () -> Void
    let onSwitchLine: () -> Void
    let onOpenMediaInfo: () -> Void
    @State private var hoverBox = DonbyMenuHoverBox()

    var body: some View {
        let stats = statsStore.kernelStats
        let isColorModified = !colorPipelineState.isDefault
        let tooltip = isColorModified
            ? "解码与显示信息 · 色彩管理: \(colorPipelineState.drawerSummary)"
            : "解码与显示信息"

        ZStack {
            PlayerDecoderCircleVisual(
                accentColor: accentColor,
                isColorModified: isColorModified,
                hoverBox: hoverBox
            )
            .allowsHitTesting(false)

            Menu {
                Section("媒体信息") {
                    Text("解码: \(stats.is_hw_accelerated ? "硬件解码" : "软件解码")")
                    Text("动态范围: \(stats.is_dolby_vision ? "Dolby Vision" : (stats.is_hdr ? "HDR10" : "SDR"))")
                    Text("分辨率: \(PlayerMediaSpecFormatter.resolutionString(stats: stats, currentItem: currentItem))")
                    Text("帧率: \(PlayerMediaSpecFormatter.fpsString(stats: stats))")
                    if let br = PlayerMediaSpecFormatter.bitrateString(stats: stats, currentItem: currentItem) {
                        Text("码率: \(br)")
                    }
                }
                Divider()
                Section("解码与线路") {
                    Button(enableHardwareDecode ? "切换为软件解码" : "启用硬件解码") {
                        onToggleHardwareDecode()
                    }
                    Button("切换播放线路 (\(activeLineName))...") {
                        onSwitchLine()
                    }
                }
                Divider()
                Section("色彩管理") {
                    dynamicRangeSubmenu(stats: stats)
                    dynamicRangeBoostSubmenu
                    colorModeSubmenu
                    textureSubmenu
                    if isColorModified {
                        Button("恢复默认色彩") {
                            colorPipelineState.resetToDefault()
                        }
                    }
                }
                Divider()
                Button("查看详细流媒体参数...") {
                    onOpenMediaInfo()
                }
            } label: {
                Color.clear
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .contentShape(Circle())
            .onHover { hoverBox.setHovered($0) }
        }
        .frame(width: 26, height: 26)
        .help(tooltip)
    }

    @ViewBuilder
    private func dynamicRangeSubmenu(stats: DKRuntimeStats) -> some View {
        Menu("动态范围 (\(colorPipelineState.dynamicRange.displayTitle))") {
            ForEach(PlayerDynamicRangeTarget.allCases) { target in
                let isAvailable = PlayerColorPipelineState.isDynamicRangeTargetAvailable(
                    target,
                    isDolbyVision: stats.is_dolby_vision,
                    isHDR: stats.is_hdr
                )
                Button {
                    colorPipelineState.dynamicRange = target
                } label: {
                    menuOptionLabel(
                        target.displayTitle,
                        isSelected: colorPipelineState.dynamicRange == target
                    )
                }
                .disabled(!isAvailable)
            }
        }
    }

    @ViewBuilder
    private var dynamicRangeBoostSubmenu: some View {
        Menu("动态范围提升 (\(colorPipelineState.dynamicRangeBoost.displayTitle))") {
            ForEach(PlayerDynamicRangeBoost.allCases) { level in
                Button {
                    colorPipelineState.dynamicRangeBoost = level
                } label: {
                    menuOptionLabel(
                        level.displayTitle,
                        isSelected: colorPipelineState.dynamicRangeBoost == level
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var colorModeSubmenu: some View {
        Menu("色彩模式 (\(colorPipelineState.colorMode.displayTitle))") {
            ForEach(PlayerColorMode.allCases) { mode in
                Button {
                    colorPipelineState.colorMode = mode
                } label: {
                    menuOptionLabel(
                        mode.displayTitle,
                        isSelected: colorPipelineState.colorMode == mode
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var textureSubmenu: some View {
        Menu("画面纹理 (\(colorPipelineState.textureMenuValueTitle))") {
            ForEach(PlayerTextureMode.allCases) { mode in
                Button {
                    colorPipelineState.textureMode = mode
                } label: {
                    menuOptionLabel(
                        mode.displayTitle,
                        isSelected: colorPipelineState.textureMode == mode
                    )
                }
            }
            Divider()
            Section("纹理强度") {
                ForEach(PlayerTextureStrength.allCases) { strength in
                    Button {
                        colorPipelineState.textureStrength = strength
                    } label: {
                        menuOptionLabel(
                            strength.displayTitle,
                            isSelected: colorPipelineState.textureStrength == strength
                        )
                    }
                    .disabled(colorPipelineState.textureMode == .off)
                }
            }
        }
    }

    @ViewBuilder
    private func menuOptionLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}
