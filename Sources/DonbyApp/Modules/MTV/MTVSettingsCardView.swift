import SwiftUI
import DonbyCore

public struct MTVSettingsCardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel

    public init(viewModel: MTVViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("mtv.settings.section", "MTV 舞台模块"))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(appState.accentColor.opacity(0.16))
                    Image(systemName: "music.mic")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(appState.accentColor)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("mtv.settings.enableTitle", "启用 MTV 舞台"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(L10n.t("mtv.settings.enableSubtitle", "聚合演唱会、MV、音乐服务器与外部音源，支持章节切歌与随机漫游。"))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                Toggle("", isOn: Binding(
                    get: { viewModel.isEnabled },
                    set: { viewModel.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(
                    DonbySwitchToggleStyle(
                        isLightMode: isLight,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor
                    )
                )
            }

            if viewModel.isEnabled {
                Divider().opacity(isLight ? 0.28 : 0.12)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("mtv.settings.aggregateTitle", "跨服聚合模式"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                        Text(L10n.t("mtv.settings.aggregateSubtitle", "关闭后切换为单服隔离浏览，可在 MTV 首页快速切换数据源。"))
                            .font(.system(size: 11))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { viewModel.isAggregateServersEnabled },
                        set: { viewModel.setAggregateServersEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(
                        DonbySwitchToggleStyle(
                            isLightMode: isLight,
                            accentColor: appState.accentColor,
                            accentTextColor: appState.accentTextColor,
                            compact: true
                        )
                    )
                }

                if !viewModel.sources.isEmpty {
                    Divider().opacity(isLight ? 0.24 : 0.10)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.t("mtv.settings.sourcesChecklist", "参与聚合的数据源"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))

                        ForEach(viewModel.sources) { source in
                            let isIncluded = !viewModel.disabledSourceIds.contains(source.id)
                            HStack(spacing: 10) {
                                Image(systemName: source.kind.systemImage)
                                    .font(.system(size: 12))
                                    .foregroundStyle(isIncluded ? appState.accentColor : DonbyGlassPalette.secondaryText(for: style))
                                    .frame(width: 18)
                                Text(source.displayName)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { isIncluded },
                                    set: { newValue in
                                        let currentlyDisabled = viewModel.disabledSourceIds.contains(source.id)
                                        if newValue == currentlyDisabled {
                                            viewModel.toggleSourceEnabled(source.id)
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(
                                    DonbySwitchToggleStyle(
                                        isLightMode: isLight,
                                        accentColor: appState.accentColor,
                                        accentTextColor: appState.accentTextColor,
                                        compact: true
                                    )
                                )
                            }
                        }
                    }
                }

                Divider().opacity(isLight ? 0.24 : 0.10)

                HStack(spacing: 10) {
                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.settings.uhdPartitions", "UHDNow 分区映射"),
                        systemImage: "sparkles.tv",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        viewModel.showUHDPartitionSheet = true
                    }

                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.settings.externalSources", "管理外部音源"),
                        systemImage: "externaldrive.connected.to.line.below",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        viewModel.showExternalSourcesSheet = true
                    }

                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(DonbyGlassPalette.cardBackground(for: style))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: style == .lightFrosted ? 0.9 : 0.6)
        )
        .shadow(
            color: DonbyGlassPalette.cardShadow(for: style),
            radius: style == .lightFrosted ? 8 : 0,
            y: style == .lightFrosted ? 2 : 0
        )
        .animation(.easeOut(duration: 0.18), value: viewModel.isEnabled)
    }
}
