import SwiftUI
import DonbyCore

/// Platform priority card for the danmaku settings tab: mode picker, per-platform enable toggles
/// and up/down reorder. Reads and mutates `DanmakuSettingsStore.priority` only through the store's
/// priority members (`setPriorityMode`, `movePlatform`, `setPlatformEnabled`, `resetPriority`).
struct DanmakuPrioritySettingsCard: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = DanmakuSettingsStore.shared

    private var isLight: Bool { appState.isLightMode }
    private var primaryText: Color { DonbyGlassPalette.primaryText(isLight: isLight) }
    private var secondaryText: Color { DonbyGlassPalette.secondaryText(isLight: isLight) }
    private var subtleFill: Color { DanmakuSettingsChrome.subtleFill(isLight: isLight) }
    private var enabledCount: Int { store.priority.platforms.filter(\.isEnabled).count }

    private var modeBinding: Binding<DanmakuSourcePriorityMode> {
        Binding(
            get: { store.priority.mode },
            set: { store.setPriorityMode($0) }
        )
    }

    var body: some View {
        DanmakuSettingsCardContainer(spacing: 14) {
            header

            VStack(alignment: .leading, spacing: 6) {
                DonbySegmentedControl(
                    options: DanmakuSourcePriorityMode.allCases,
                    selection: modeBinding,
                    isLightMode: isLight,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    expandsEqually: true,
                    title: { $0.displayName }
                )
                Text(store.priority.mode.hint)
                    .font(.system(size: 11))
                    .foregroundStyle(secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("danmaku.priority.label.001", "平台优先级"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(secondaryText)
                ForEach(Array(store.priority.platforms.enumerated()), id: \.element.id) { index, entry in
                    platformRow(entry, index: index, total: store.priority.platforms.count)
                }
            }

            Text(L10n.t("danmaku.priority.label.002", "仅对返回平台信息的弹幕源生效；未标注平台的结果不会被过滤，按「其他」的位置排序"))
                .font(.system(size: 10.5))
                .foregroundStyle(secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("danmaku.priority.label.003", "弹幕优先级"))
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(primaryText)
                Text(L10n.t("danmaku.priority.label.004", "决定多个弹幕源与视频平台的匹配顺序"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(secondaryText)
            }
            Spacer()
            if !store.priority.isDefault {
                Button(L10n.t("danmaku.priority.action.005", "恢复默认")) {
                    store.resetPriority()
                    appState.showToast(L10n.t("danmaku.priority.toast.006", "已恢复默认优先级"), icon: "arrow.counterclockwise")
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(appState.accentColor)
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Platform Row

    private func platformRow(_ entry: DanmakuPlatformPriority, index: Int, total: Int) -> some View {
        let platform = entry.platform
        let isLastEnabled = entry.isEnabled && enabledCount == 1

        return HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(secondaryText)
                .frame(width: 18)

            Text(platform.displayName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(entry.isEnabled ? primaryText : secondaryText)

            Spacer()

            HStack(spacing: 4) {
                DanmakuIconActionButton("chevron.up", help: L10n.t("danmaku.priority.text.007", "提高优先级"), disabled: index == 0) {
                    store.movePlatform(platform, direction: -1)
                }
                DanmakuIconActionButton("chevron.down", help: L10n.t("danmaku.priority.text.008", "降低优先级"), disabled: index == total - 1) {
                    store.movePlatform(platform, direction: 1)
                }
            }

            Toggle("", isOn: Binding(
                get: { store.priority.isEnabled(platform) },
                set: { store.setPlatformEnabled(platform, $0) }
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
            .disabled(isLastEnabled)
            .opacity(isLastEnabled ? 0.5 : 1)
            .help(isLastEnabled ? L10n.t("danmaku.priority.text.011", "至少保留一个启用的平台") : (entry.isEnabled ? L10n.t("danmaku.priority.text.010", "停用该平台") : L10n.t("danmaku.priority.text.009", "启用该平台")))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(subtleFill))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.f("danmaku.priority.label.012", "第%1$@位 %2$@", "\(index + 1)", "\(platform.displayName)"))
    }
}
