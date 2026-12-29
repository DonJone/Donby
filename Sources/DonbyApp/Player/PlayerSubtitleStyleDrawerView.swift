import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

/// Non-observable box holding preview-throttling and debounced commit tasks so
/// 120Hz slider drags never trigger redundant SwiftUI updates or UserDefaults writes.
private final class SubtitleDrawerSliderBox {
    var lastPreviewUptime: TimeInterval = 0
    var lastAppliedPreview: SubtitleStyleConfiguration? = nil
    var pendingPreviewTask: Task<Void, Never>? = nil
    var pendingCommitTask: Task<Void, Never>? = nil
}

struct PlayerSubtitleStyleDrawerView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var alignmentCoordinator = SubtitleAlignmentCoordinator.shared
    let hasActivePrimary: Bool
    let hasActiveSecondary: Bool
    let hasPlayerHandle: Bool
    let isAutoAligningSubtitle: Bool
    let lastAutoAlignSummary: String?
    let lastSubtitleAlignUndo: SubtitleAlignUndoState?
    let secondarySubtitleTimeScale: Double
    let isSecondaryAlignedToPrimary: Bool
    let accentTint: Color
    let onAutoAlignAudio: () -> Void
    let onAutoAlignDual: () -> Void
    let onUndoAlign: () -> Void
    let onResetScale: () -> Void
    let onLivePreviewStyle: ((SubtitleStyleConfiguration) -> Void)?
    let drawerDelayStepButton: (String, @escaping () -> Void) -> AnyView

    @State private var showMoreSubtitleOptions: Bool = false
    @State private var draftScale: Double? = nil
    @State private var draftVerticalPos: Double? = nil
    @State private var draftSecondaryScale: Double? = nil
    @State private var draftDualGapPx: Double? = nil
    @State private var draftBorderWidth: Double? = nil
    @State private var sliderBox = SubtitleDrawerSliderBox()

    private var activeAlignmentMode: SubtitleAlignmentMode {
        isAutoAligningSubtitle ? alignmentCoordinator.mode : .none
    }

    private var activeScale: Double {
        draftScale ?? appState.subtitleStyle.scale
    }

    private var activeVerticalPos: Double {
        draftVerticalPos ?? appState.subtitleStyle.verticalPositionPercent
    }

    private var activeSecondaryScale: Double {
        draftSecondaryScale ?? appState.subtitleStyle.secondaryScale
    }

    private var activeDualGapPx: Double {
        draftDualGapPx ?? appState.subtitleStyle.dualSubtitleGapPx
    }

    private var activeBorderWidth: Double {
        draftBorderWidth ?? appState.subtitleStyle.borderWidth
    }

    private func makeDraftStyle(base: SubtitleStyleConfiguration) -> SubtitleStyleConfiguration {
        var preview = base
        if let s = draftScale { preview.scale = s }
        if let v = draftVerticalPos { preview.verticalPositionPercent = v }
        if let sec = draftSecondaryScale { preview.secondaryScale = sec }
        if let gap = draftDualGapPx { preview.dualSubtitleGapPx = gap }
        if let border = draftBorderWidth { preview.borderWidth = border }
        return preview
    }

    private func scheduleLivePreview(_ preview: SubtitleStyleConfiguration, immediate: Bool = false) {
        guard onLivePreviewStyle != nil else { return }
        if preview == sliderBox.lastAppliedPreview { return }
        let now = ProcessInfo.processInfo.systemUptime
        if immediate || (now - sliderBox.lastPreviewUptime >= 0.033 && sliderBox.pendingPreviewTask == nil) {
            sliderBox.pendingPreviewTask?.cancel()
            sliderBox.pendingPreviewTask = nil
            sliderBox.lastPreviewUptime = now
            sliderBox.lastAppliedPreview = preview
            onLivePreviewStyle?(preview)
            return
        }
        sliderBox.pendingPreviewTask?.cancel()
        sliderBox.pendingPreviewTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 33_000_000)
            guard !Task.isCancelled else { return }
            sliderBox.pendingPreviewTask = nil
            let latest = makeDraftStyle(base: appState.subtitleStyle)
            guard latest != sliderBox.lastAppliedPreview else { return }
            sliderBox.lastPreviewUptime = ProcessInfo.processInfo.systemUptime
            sliderBox.lastAppliedPreview = latest
            onLivePreviewStyle?(latest)
        }
    }

    private func scheduleDebouncedCommit() {
        sliderBox.pendingCommitTask?.cancel()
        sliderBox.pendingCommitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            sliderBox.pendingCommitTask = nil
            commitPendingDrafts()
        }
    }

    private func commitPendingDrafts() {
        sliderBox.pendingCommitTask?.cancel()
        sliderBox.pendingCommitTask = nil
        sliderBox.pendingPreviewTask?.cancel()
        sliderBox.pendingPreviewTask = nil
        let hasDraft = draftScale != nil
            || draftVerticalPos != nil
            || draftSecondaryScale != nil
            || draftDualGapPx != nil
            || draftBorderWidth != nil
        guard hasDraft else { return }
        let updated = makeDraftStyle(base: appState.subtitleStyle)
        draftScale = nil
        draftVerticalPos = nil
        draftSecondaryScale = nil
        draftDualGapPx = nil
        draftBorderWidth = nil
        if updated != appState.subtitleStyle {
            appState.subtitleStyle = updated
        }
    }

    private func clearAllDraftsAndTasks() {
        sliderBox.pendingPreviewTask?.cancel()
        sliderBox.pendingPreviewTask = nil
        sliderBox.pendingCommitTask?.cancel()
        sliderBox.pendingCommitTask = nil
        sliderBox.lastAppliedPreview = nil
        draftScale = nil
        draftVerticalPos = nil
        draftSecondaryScale = nil
        draftDualGapPx = nil
        draftBorderWidth = nil
    }

    private func draftSliderBinding(
        current: @escaping () -> Double,
        assignDraft: @escaping (Double) -> Void
    ) -> Binding<Double> {
        Binding(
            get: current,
            set: { newVal in
                sliderBox.pendingCommitTask?.cancel()
                sliderBox.pendingCommitTask = nil
                assignDraft(newVal)
                scheduleLivePreview(makeDraftStyle(base: appState.subtitleStyle))
            }
        )
    }

    private func handleSliderEditingChanged(_ editing: Bool) {
        if editing {
            sliderBox.pendingCommitTask?.cancel()
            sliderBox.pendingCommitTask = nil
        } else {
            scheduleLivePreview(makeDraftStyle(base: appState.subtitleStyle), immediate: true)
            scheduleDebouncedCommit()
        }
    }

    private var scaleBinding: Binding<Double> {
        draftSliderBinding(
            current: { activeScale },
            assignDraft: { draftScale = $0 }
        )
    }

    private var verticalPosBinding: Binding<Double> {
        draftSliderBinding(
            current: { activeVerticalPos },
            assignDraft: { draftVerticalPos = $0 }
        )
    }

    private var secondaryScaleBinding: Binding<Double> {
        draftSliderBinding(
            current: { activeSecondaryScale },
            assignDraft: { draftSecondaryScale = $0 }
        )
    }

    private var dualGapPxBinding: Binding<Double> {
        draftSliderBinding(
            current: { activeDualGapPx },
            assignDraft: { draftDualGapPx = $0 }
        )
    }

    private var borderWidthBinding: Binding<Double> {
        draftSliderBinding(
            current: { activeBorderWidth },
            assignDraft: { draftBorderWidth = $0 }
        )
    }

    private enum DualLayoutOption: Int, CaseIterable, Identifiable, Hashable {
        case bottomPaired = 0
        case split = 1

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .bottomPaired:
                return L10n.t("subtitle.style.dual_layout.bottom_paired", "底部语义配对")
            case .split:
                return L10n.t("subtitle.style.dual_layout.split", "主底副顶分离")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
        // 样式与对齐 — DonbyPanelKit card stack
        DonbyPanelCard {
            DonbyPanelSectionHeader(
                L10n.t("subtitle.style.align_section", "智能对齐与延迟"),
                systemImage: "waveform.badge.magnifyingglass"
            )

            HStack(spacing: 6) {
                let audioAlignDisabled = (!hasActivePrimary || isAutoAligningSubtitle || !hasPlayerHandle)
                DonbyPanelActionButton(
                    L10n.t("subtitle.align.audio", "字音对齐"),
                    systemImage: "waveform",
                    role: .secondary,
                    accentTint: accentTint,
                    isMonochrome: appState.isMonochromeTheme,
                    isLoading: activeAlignmentMode == .audioToSubtitle,
                    isDisabled: audioAlignDisabled,
                    fullWidth: true,
                    action: onAutoAlignAudio
                )
                .help(L10n.t("subtitle.align.audio_help", "以音轨为基准，通过 Silero VAD 自动校准字幕时间轴"))

                let dualAlignDisabled = (!hasActivePrimary || !hasActiveSecondary || isAutoAligningSubtitle || !hasPlayerHandle)
                DonbyPanelActionButton(
                    L10n.t("subtitle.align.dual", "双字对齐"),
                    systemImage: "arrow.left.arrow.right",
                    role: .secondary,
                    accentTint: accentTint,
                    isMonochrome: appState.isMonochromeTheme,
                    isLoading: activeAlignmentMode == .dualSubtitles,
                    isDisabled: dualAlignDisabled,
                    fullWidth: true,
                    action: onAutoAlignDual
                )
                .help(L10n.t("subtitle.align.dual_help", "对齐主/副字幕偏移及 23.976/25fps 帧率漂移（自动校验音轨基准）"))

                if isAutoAligningSubtitle {
                    DonbyPanelActionButton(
                        L10n.t("player.common.cancel", "取消"),
                        role: .secondary,
                        accentTint: accentTint,
                        isMonochrome: appState.isMonochromeTheme
                    ) {
                        alignmentCoordinator.cancel()
                        appState.showToast(L10n.t("subtitle.align.toast.cancelled", "已取消字幕对齐"), icon: "xmark.circle")
                    }
                } else if lastSubtitleAlignUndo != nil {
                    DonbyPanelActionButton(
                        L10n.t("subtitle.style.undo", "撤销"),
                        role: .secondary,
                        accentTint: accentTint,
                        isMonochrome: appState.isMonochromeTheme,
                        action: onUndoAlign
                    )
                }
            }

            if let summary = lastAutoAlignSummary {
                HStack(spacing: 6) {
                    Text(summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(2)
                    Spacer()
                    if abs(secondarySubtitleTimeScale - 1.0) > 5e-4 {
                        DonbyPanelActionButton(
                            L10n.t("subtitle.style.reset_rate", "重置速率"),
                            role: .ghost,
                            accentTint: accentTint,
                            isMonochrome: appState.isMonochromeTheme,
                            action: onResetScale
                        )
                    }
                }
            }

            HStack(spacing: 5) {
                Text(L10n.t("subtitle.style.primary_delay", "主延迟"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                Text(PlayerView.formatSubtitleDelay(appState.subtitleStyle.primaryDelaySeconds))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                drawerDelayStepButton("-0.5s") { appState.subtitleStyle.primaryDelaySeconds = max(-120, appState.subtitleStyle.primaryDelaySeconds - 0.5) }
                drawerDelayStepButton("0") { appState.subtitleStyle.primaryDelaySeconds = 0 }
                drawerDelayStepButton("+0.5s") { appState.subtitleStyle.primaryDelaySeconds = min(120, appState.subtitleStyle.primaryDelaySeconds + 0.5) }
            }

            if hasActiveSecondary {
                HStack(spacing: 5) {
                    Text(L10n.t("subtitle.style.secondary_delay", "副延迟"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.80))
                    Text(PlayerView.formatSubtitleDelay(appState.subtitleStyle.secondaryDelaySeconds))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                    Spacer()
                    drawerDelayStepButton("-0.5s") { appState.subtitleStyle.secondaryDelaySeconds = max(-120, appState.subtitleStyle.secondaryDelaySeconds - 0.5) }
                    drawerDelayStepButton("0") { appState.subtitleStyle.secondaryDelaySeconds = 0 }
                    drawerDelayStepButton("+0.5s") { appState.subtitleStyle.secondaryDelaySeconds = min(120, appState.subtitleStyle.secondaryDelaySeconds + 0.5) }
                }
            }
        }

        DonbyPanelCard {
            DonbyPanelSectionHeader(
                L10n.t("subtitle.style.basic_section", "基础样式"),
                systemImage: "textformat.size"
            ) {
                DonbyPanelActionButton(
                    L10n.t("player.common.restore_defaults", "恢复默认"),
                    role: .ghost,
                    accentTint: accentTint,
                    isMonochrome: appState.isMonochromeTheme
                ) {
                    clearAllDraftsAndTasks()
                    let prevDelay1 = appState.subtitleStyle.primaryDelaySeconds
                    let prevDelay2 = appState.subtitleStyle.secondaryDelaySeconds
                    var fresh = SubtitleStyleConfiguration()
                    fresh.primaryDelaySeconds = prevDelay1
                    fresh.secondaryDelaySeconds = prevDelay2
                    appState.subtitleStyle = fresh
                }
            }

            DonbyPanelSliderRow(
                title: L10n.t("subtitle.style.size", "大小"),
                valueText: String(format: "%.2fx", activeScale),
                value: scaleBinding,
                in: 0.6...1.8,
                step: 0.05,
                accentTint: accentTint,
                showReset: abs(activeScale - 1.0) > 0.01,
                onReset: {
                    draftScale = nil
                    appState.subtitleStyle.scale = 1.0
                },
                onEditingChanged: { editing in
                    handleSliderEditingChanged(editing)
                }
            )

            DonbyPanelSliderRow(
                title: L10n.t("subtitle.style.position", "位置"),
                valueText: "\(Int(activeVerticalPos))%",
                value: verticalPosBinding,
                in: 60...100,
                step: 1,
                accentTint: accentTint,
                showReset: abs(activeVerticalPos - 92.0) > 0.5,
                onReset: {
                    draftVerticalPos = nil
                    appState.subtitleStyle.verticalPositionPercent = 92.0
                },
                onEditingChanged: { editing in
                    handleSliderEditingChanged(editing)
                }
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("subtitle.style.transform", "简繁转换"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                DonbyPanelSegmentedControl(
                    options: SubtitleTextTransform.allCases,
                    selection: appState.subtitleStyle.transform,
                    title: { $0.shortTitle },
                    onSelect: { appState.subtitleStyle.transform = $0 }
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("subtitle.pgsSR.title", "PGS 字幕超分"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                DonbyPanelSegmentedControl(
                    options: SubtitlePGSSuperResolution.allCases,
                    selection: appState.subtitleStyle.pgsSuperResolution,
                    title: { $0.shortTitle },
                    onSelect: { appState.subtitleStyle.pgsSuperResolution = $0 }
                )
            }
        }

        DonbyPanelCard {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showMoreSubtitleOptions.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                    Text(L10n.t("subtitle.style.advanced_section", "高级外观"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.52))
                        .rotationEffect(.degrees(showMoreSubtitleOptions ? 90 : 0))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showMoreSubtitleOptions {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(L10n.t("subtitle.style.unify_pingfang", "统一苹方与影院双语配对"), isOn: $appState.subtitleStyle.unifyPingFangFont)
                    Toggle(L10n.t("subtitle.style.enhance_secondary_gold", "外语经典橙金增强"), isOn: $appState.subtitleStyle.enhanceSecondaryYellow)

                    DonbyPanelSliderRow(
                        title: L10n.t("subtitle.style.secondary_scale_label", "外语副行比例"),
                        valueText: String(format: "%.2fx", activeSecondaryScale),
                        value: secondaryScaleBinding,
                        in: 0.45...0.90,
                        step: 0.02,
                        accentTint: accentTint,
                        showReset: abs(activeSecondaryScale - 0.60) > 0.01,
                        onReset: {
                            draftSecondaryScale = nil
                            appState.subtitleStyle.secondaryScale = 0.60
                        },
                        onEditingChanged: { editing in
                            handleSliderEditingChanged(editing)
                        }
                    )

                    DonbyPanelSliderRow(
                        title: L10n.t("subtitle.style.dual_gap_label", "双语行间距"),
                        valueText: String(format: "%.0f px", activeDualGapPx),
                        value: dualGapPxBinding,
                        in: 2...20,
                        step: 1,
                        accentTint: accentTint,
                        onEditingChanged: { editing in
                            handleSliderEditingChanged(editing)
                        }
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("subtitle.style.dual_layout", "双语排版"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                        DonbyPanelSegmentedControl(
                            options: DualLayoutOption.allCases,
                            selection: DualLayoutOption(rawValue: appState.subtitleStyle.dualLayoutMode) ?? .bottomPaired,
                            title: { $0.title },
                            onSelect: { appState.subtitleStyle.dualLayoutMode = $0.rawValue }
                        )
                    }

                    if appState.subtitleStyle.dualLayoutMode == 0 {
                        Toggle(L10n.t("subtitle.style.primary_on_top", "主字幕在上、副字幕在下"), isOn: $appState.subtitleStyle.primaryOnTop)
                    }

                    DonbyPanelSliderRow(
                        title: L10n.t("subtitle.style.border_width_label", "描边宽度"),
                        valueText: String(format: "%.1f", activeBorderWidth),
                        value: borderWidthBinding,
                        in: 0...6,
                        step: 0.25,
                        accentTint: accentTint,
                        onEditingChanged: { editing in
                            handleSliderEditingChanged(editing)
                        }
                    )

                    HStack {
                        Text(L10n.t("subtitle.style.hdr_brightness", "HDR 亮度"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                        Spacer()
                        DonbyPanelMenuButton(
                            title: appState.subtitleStyle.hdrPeakNits.title,
                            isHighlighted: false,
                            accentTint: accentTint,
                            isMonochrome: appState.isMonochromeTheme,
                            fullWidth: false
                        ) {
                            ForEach(SubtitleHDRPeakNits.allCases) { nits in
                                Toggle(
                                    nits.title,
                                    isOn: Binding(
                                        get: { appState.subtitleStyle.hdrPeakNits == nits },
                                        set: { _ in appState.subtitleStyle.hdrPeakNits = nits }
                                    )
                                )
                            }
                        }
                    }

                    Toggle(L10n.t("subtitle.style.override_ass", "完全覆盖内封 ASS 样式"), isOn: $appState.subtitleStyle.overrideASSStyle)
                    Toggle(L10n.t("subtitle.style.forced_only", "仅保留强制字幕 (Forced)"), isOn: $appState.subtitleStyle.forcedOnly)
                    Toggle(L10n.t("subtitle.style.anti_occlusion", "控制栏显示时上移字幕"), isOn: $appState.subtitleStyle.antiOcclusionEnabled)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.88))
                .toggleStyle(
                    DonbySwitchToggleStyle(
                        isLightMode: false,
                        accentColor: accentTint,
                        accentTextColor: appState.isMonochromeTheme ? .black : .white,
                        compact: true
                    )
                )
                .padding(.top, 4)
            }
        }
        }
        .onDisappear {
            commitPendingDrafts()
        }
    }
}

struct PlayerSubtitleQuickEnhancementMenus: View {
    @Binding var subtitleStyle: SubtitleStyleConfiguration

    var body: some View {
        Menu(L10n.f("subtitle.menu.transform", "实时简繁转换 (%@)", String(describing: subtitleStyle.transform.shortTitle))) {
            ForEach(SubtitleTextTransform.allCases) { tf in
                Toggle(
                    tf.title,
                    isOn: Binding(
                        get: { subtitleStyle.transform == tf },
                        set: { _ in subtitleStyle.transform = tf }
                    )
                )
            }
        }
        Menu(L10n.f("subtitle.menu.pgs_sr", "PGS 字幕超分 (%@)", String(describing: subtitleStyle.pgsSuperResolution.shortTitle))) {
            ForEach(SubtitlePGSSuperResolution.allCases) { mode in
                Toggle(
                    mode.title,
                    isOn: Binding(
                        get: { subtitleStyle.pgsSuperResolution == mode },
                        set: { _ in subtitleStyle.pgsSuperResolution = mode }
                    )
                )
            }
        }
    }
}
