import SwiftUI
import AppKit
import AVKit
import DonbyCore
import DonbyNetwork

private extension Color {
    static var castErrorRed: Color {
        Color(
            red: DonbySemanticPalette.errorRedRGB.r,
            green: DonbySemanticPalette.errorRedRGB.g,
            blue: DonbySemanticPalette.errorRedRGB.b
        )
    }
}

private struct CastGlassRect: View {
    var cornerRadius: CGFloat = 9
    var fill: Color
    var stroke: Color
    var lineWidth: CGFloat = 0.7

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(stroke, lineWidth: lineWidth)
            )
    }
}

@MainActor
private func castDeviceDisplayName(_ controller: DonbyCastController, fallback: String) -> String {
    if let name = controller.activeDevice?.name, !name.isEmpty { return name }
    switch controller.phase {
    case .connecting(let name), .buffering(let name), .playing(let name), .paused(let name):
        return name
    default:
        return fallback
    }
}

// MARK: - Top Bar Cast Pill Button

struct PlayerTopCastButton: View {
    @ObservedObject var castController: DonbyCastController
    let accentTint: Color
    let onSelectDevice: (CastDevice) -> Void
    let onSwitchDeliveryMode: (CastDeliveryMode) -> Void
    let onStopCasting: () -> Void
    let onInteraction: () -> Void

    @State private var showPicker: Bool = false
    @State private var isHovered: Bool = false

    private var activeDeviceLabel: String {
        castDeviceDisplayName(castController, fallback: L10n.t("player.cast.button.title", "投屏"))
    }

    var body: some View {
        let isActive = castController.isCastingActive
        Button {
            showPicker.toggle()
            onInteraction()
        } label: {
            HStack(spacing: 5) {
                if isActive {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: Color.white.opacity(0.6), radius: 2)
                }
                Image(systemName: "airplayvideo")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(isActive ? activeDeviceLabel : L10n.t("player.cast.button.title", "投屏"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: isActive ? 104 : nil)
            }
            .foregroundStyle(isActive ? .white : .white.opacity(isHovered ? 0.96 : 0.78))
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(isActive
                        ? accentTint.opacity(isHovered ? 0.90 : 0.80)
                        : Color(red: 0.06, green: 0.065, blue: 0.08).opacity(isHovered ? 0.86 : 0.72))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(isActive ? 0.38 : (isHovered ? 0.28 : 0.18)), lineWidth: 0.7)
                    )
            )
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.14), value: isHovered)
            .animation(.easeOut(duration: 0.16), value: isActive)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isActive
            ? L10n.f("player.cast.button.help_active", "正在投屏到 %@（点击切换设备或断开）", activeDeviceLabel)
            : L10n.t("player.cast.button.help_idle", "局域网投屏 (AirPlay / DLNA)"))
        .popover(isPresented: $showPicker, arrowEdge: .bottom) {
            PlayerCastDevicePopoverView(
                castController: castController,
                accentTint: accentTint,
                onSelectDevice: { device in
                    onInteraction()
                    onSelectDevice(device)
                    showPicker = false
                },
                onSwitchDeliveryMode: { mode in
                    onInteraction()
                    onSwitchDeliveryMode(mode)
                },
                onStopCasting: {
                    onInteraction()
                    onStopCasting()
                    showPicker = false
                }
            )
        }
    }
}

// MARK: - Cast Device Popover

struct PlayerCastDevicePopoverView: View {
    @ObservedObject var castController: DonbyCastController
    let accentTint: Color
    let onSelectDevice: (CastDevice) -> Void
    let onSwitchDeliveryMode: (CastDeliveryMode) -> Void
    let onStopCasting: () -> Void

    @State private var isRefreshSpinning: Bool = false
    @State private var isRefreshHovered: Bool = false
    @State private var isStopHovered: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            deliveryModeSegmentedBar
            if let errorMessage = castController.lastError, !errorMessage.isEmpty {
                errorBanner(errorMessage)
            }
            deviceListSection
            footerSection
        }
        .padding(14)
        .frame(width: 310)
        .background(
            ZStack {
                PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .withinWindow)
                Color(red: 0.055, green: 0.060, blue: 0.075).opacity(0.84)
            }
        )
        .preferredColorScheme(.dark)
        .onAppear { castController.startDiscovery() }
        .onDisappear {
            if !castController.isCastingActive { castController.stopDiscovery() }
        }
    }

    private var headerSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
            Text(L10n.t("player.cast.popover.title", "局域网投屏"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
            if castController.isDiscovering {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .tint(.white.opacity(0.72))
            }
            Spacer(minLength: 6)
            Button(action: triggerRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(isRefreshHovered ? 1.0 : 0.78))
                    .rotationEffect(.degrees(isRefreshSpinning ? 360 : 0))
                    .frame(width: 26, height: 24)
                    .background(CastGlassRect(cornerRadius: 6, fill: Color.white.opacity(isRefreshHovered ? 0.14 : 0.06), stroke: Color.white.opacity(0.10), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .disabled(isRefreshSpinning)
            .onHover { isRefreshHovered = $0 }
            .help(L10n.t("player.cast.popover.refresh", "重新扫描局域网设备"))
        }
    }

    private var deliveryModeSegmentedBar: some View {
        HStack(spacing: 4) {
            ForEach(CastDeliveryMode.allCases, id: \.self) { mode in
                CastSegmentedPillOption(
                    title: mode.displayTitle,
                    isSelected: castController.deliveryMode == mode,
                    accentTint: accentTint
                ) { onSwitchDeliveryMode(mode) }
            }
        }
        .padding(3)
        .background(CastGlassRect(cornerRadius: 9, fill: Color.white.opacity(0.055), stroke: Color.white.opacity(0.09), lineWidth: 0.65))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.castErrorRed)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(CastGlassRect(cornerRadius: 9, fill: Color.castErrorRed.opacity(0.14), stroke: Color.castErrorRed.opacity(0.36)))
    }

    private var deviceListSection: some View {
        PlayerDrawerGlassCard {
            if castController.discoveredDevices.isEmpty {
                VStack(spacing: 8) {
                    if castController.isDiscovering {
                        ProgressView().controlSize(.small).tint(.white.opacity(0.75))
                    } else {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Text(L10n.t("player.cast.popover.scanning", "正在扫描局域网 AirPlay 与 DLNA 设备..."))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .multilineTextAlignment(.center)
                    Text(L10n.t("player.cast.popover.same_lan_hint", "请确保设备与 Mac 在同一局域网或热点下"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.50))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(castController.discoveredDevices, id: \.id) { device in
                            let isActive = castController.activeDevice?.id == device.id && castController.isCastingActive
                            let isBusy = isActive && isPhaseTransitioning(castController.phase)
                            CastDeviceRow(device: device, isActive: isActive, isBusy: isBusy, accentTint: accentTint) {
                                if isActive { onStopCasting() } else { onSelectDevice(device) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 210)
            }
        }
    }

    private var footerSection: some View {
        VStack(spacing: 8) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.6)

            HStack(spacing: 8) {
                AirPlayRoutePickerRepresentable(player: castController.airPlayV2Player)
                    .frame(width: 24, height: 22)
                Text(L10n.t("player.cast.popover.system_airplay2", "系统 AirPlay 2 选择器 (Apple TV)"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(CastGlassRect(cornerRadius: 8, fill: Color.white.opacity(0.045), stroke: Color.white.opacity(0.08), lineWidth: 0.6))

            if castController.isCastingActive {
                Button(action: onStopCasting) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.laptopcomputer").font(.system(size: 11.5, weight: .semibold))
                        Text(L10n.t("player.cast.popover.disconnect_resume", "断开并切回本机"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7.5)
                    .background(CastGlassRect(
                        cornerRadius: 8,
                        fill: Color.white.opacity(isStopHovered ? 0.16 : 0.10),
                        stroke: Color.white.opacity(isStopHovered ? 0.28 : 0.16)
                    ))
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { isStopHovered = $0 }
            }
        }
    }

    private func triggerRefresh() {
        castController.refreshDiscovery()
        withAnimation(.easeInOut(duration: 0.55)) { isRefreshSpinning = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { isRefreshSpinning = false }
    }

    private func isPhaseTransitioning(_ phase: CastSessionPhase) -> Bool {
        switch phase {
        case .connecting, .buffering: return true
        default: return false
        }
    }
}

// MARK: - Segmented Pill & Device Row Helpers

private struct CastSegmentedPillOption: View {
    let title: String
    let isSelected: Bool
    let accentTint: Color
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : .white.opacity(isHovered ? 0.90 : 0.66))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5.5)
                .padding(.horizontal, 4)
                .background(CastGlassRect(
                    cornerRadius: 6.5,
                    fill: isSelected ? accentTint.opacity(0.82) : Color.white.opacity(isHovered ? 0.08 : 0.0),
                    stroke: Color.white.opacity(isSelected ? 0.28 : 0.0),
                    lineWidth: 0.65
                ))
                .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct CastDeviceRow: View {
    let device: CastDevice
    let isActive: Bool
    let isBusy: Bool
    let accentTint: Color
    let action: () -> Void
    @State private var isHovered: Bool = false

    private var iconName: String {
        switch device.protocolKind {
        case .airPlayV2: return "appletv"
        case .airPlayV1: return "airplayvideo"
        case .dlna: return "tv"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isActive ? .white : .white.opacity(0.84))
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isActive ? accentTint.opacity(0.28) : Color.white.opacity(isHovered ? 0.12 : 0.07))
                    )

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(device.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 5) {
                        Text(device.protocolBadge)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.86))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.white.opacity(isActive ? 0.18 : 0.10)))
                        Text(device.model ?? device.host)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.52))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 4)

                if isBusy {
                    ProgressView().controlSize(.mini).tint(.white.opacity(0.85))
                } else if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(accentTint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(CastGlassRect(
                cornerRadius: 9,
                fill: isActive ? accentTint.opacity(0.18) : Color.white.opacity(isHovered ? 0.09 : 0.025),
                stroke: isActive ? accentTint.opacity(0.45) : Color.white.opacity(isHovered ? 0.16 : 0.06)
            ))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - System AirPlay 2 Route Picker

struct AirPlayRoutePickerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.appearance = NSAppearance(named: .darkAqua)
        view.isRoutePickerButtonBordered = false
        view.player = player
        applyColors(to: view)
        return view
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.appearance?.name != .darkAqua { nsView.appearance = NSAppearance(named: .darkAqua) }
        if nsView.player !== player { nsView.player = player }
        applyColors(to: nsView)
    }

    private func applyColors(to view: AVRoutePickerView) {
        view.setRoutePickerButtonColor(NSColor.white.withAlphaComponent(0.82), for: .normal)
        view.setRoutePickerButtonColor(NSColor.white, for: .normalHighlighted)
        view.setRoutePickerButtonColor(NSColor.white, for: .active)
        view.setRoutePickerButtonColor(NSColor.white, for: .activeHighlighted)
    }
}

// MARK: - Full-Stage Casting Overlay

struct PlayerCastingStageOverlayView: View {
    @ObservedObject var castController: DonbyCastController
    let accentTint: Color
    let onSwitchDeliveryMode: (CastDeliveryMode) -> Void
    let onResumeLocally: () -> Void
    let onStopCasting: () -> Void

    @State private var isResumeHovered: Bool = false
    @State private var isStopHovered: Bool = false
    @State private var isModeMenuHovered: Bool = false

    private var deviceName: String {
        castDeviceDisplayName(castController, fallback: L10n.t("player.cast.stage.unknown_device", "外部设备"))
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.045, green: 0.050, blue: 0.068), Color(red: 0.020, green: 0.022, blue: 0.030), .black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [accentTint.opacity(0.14), .clear],
                center: .center,
                startRadius: 20,
                endRadius: 340
            )
            .allowsHitTesting(false)

            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(accentTint.opacity(0.16))
                        .frame(width: 62, height: 62)
                        .overlay(Circle().strokeBorder(accentTint.opacity(0.42), lineWidth: 1))
                    Image(systemName: "airplayvideo")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 6) {
                    Text(L10n.f("player.cast.stage.casting_to", "正在投屏到 %@", deviceName))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)

                    if let mediaTitle = castController.activeMediaTitle, !mediaTitle.isEmpty {
                        Text(mediaTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                HStack(spacing: 8) {
                    if let badge = castController.activeDevice?.protocolBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(accentTint.opacity(0.28)).overlay(Capsule().strokeBorder(accentTint.opacity(0.50), lineWidth: 0.7)))
                    }
                    if !castController.activeDeliverySummary.isEmpty {
                        Text(castController.activeDeliverySummary)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(Color.white.opacity(0.08)).overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.65)))
                    }
                }

                statusStrip
                actionRow
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 24)
            .frame(maxWidth: 460)
            .background(
                ZStack {
                    PlayerDarkCinemaBlurView(material: .hudWindow, blendingMode: .withinWindow)
                    Color(red: 0.055, green: 0.060, blue: 0.078).opacity(0.76)
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            )
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.13), lineWidth: 0.8))
            .shadow(color: Color.black.opacity(0.52), radius: 28, y: 12)
            .padding(.horizontal, 24)
        }
        .preferredColorScheme(.dark)
    }

    private var statusStrip: some View {
        HStack(spacing: 10) {
            phaseIndicatorView
            Spacer(minLength: 8)
            if castController.activeWireSpeedMBs > 0.05 {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.60))
                    Text(String(format: "%.1f MB/s", castController.activeWireSpeedMBs))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(CastGlassRect(cornerRadius: 10, fill: Color.white.opacity(0.055), stroke: Color.white.opacity(0.09), lineWidth: 0.65))
    }

    @ViewBuilder
    private var phaseIndicatorView: some View {
        switch castController.phase {
        case .connecting:
            HStack(spacing: 7) {
                ProgressView().controlSize(.mini).tint(.white.opacity(0.85))
                Text(L10n.t("player.cast.phase.connecting", "连接中..."))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
            }
        case .buffering:
            HStack(spacing: 7) {
                ProgressView().controlSize(.mini).tint(.white.opacity(0.85))
                Text(L10n.t("player.cast.phase.buffering", "正在缓冲..."))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
            }
        case .playing:
            HStack(spacing: 7) {
                Circle().fill(accentTint).frame(width: 7, height: 7)
                Text(L10n.t("player.cast.phase.playing", "播放中"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
            }
        case .paused:
            HStack(spacing: 7) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.76))
                Text(L10n.t("player.cast.phase.paused", "已暂停"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
            }
        case .failed(let message):
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.castErrorRed)
                Text(message)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(2)
            }
        case .idle, .stopped:
            Text(L10n.t("player.cast.phase.stopped", "已断开投屏"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.68))
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(CastDeliveryMode.allCases, id: \.self) { mode in
                    Button { onSwitchDeliveryMode(mode) } label: {
                        if castController.deliveryMode == mode {
                            Label(mode.displayTitle, systemImage: "checkmark")
                        } else {
                            Text(mode.displayTitle)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 11, weight: .semibold))
                    Text(castController.deliveryMode.displayTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .foregroundStyle(.white.opacity(0.90))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(CastGlassRect(cornerRadius: 9, fill: Color.white.opacity(isModeMenuHovered ? 0.14 : 0.08), stroke: Color.white.opacity(0.14)))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .onHover { isModeMenuHovered = $0 }

            Button(action: onResumeLocally) {
                HStack(spacing: 5) {
                    Image(systemName: "play.laptopcomputer").font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.t("player.cast.stage.resume_local", "切回本机播放"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(CastGlassRect(cornerRadius: 9, fill: accentTint.opacity(isResumeHovered ? 0.90 : 0.78), stroke: Color.white.opacity(0.28)))
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isResumeHovered = $0 }

            Button(action: onStopCasting) {
                HStack(spacing: 5) {
                    Image(systemName: "xmark.circle").font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.t("player.cast.stage.disconnect", "断开投屏"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(isStopHovered ? 1.0 : 0.84))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(CastGlassRect(cornerRadius: 9, fill: Color.white.opacity(isStopHovered ? 0.14 : 0.07), stroke: Color.white.opacity(isStopHovered ? 0.22 : 0.12)))
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isStopHovered = $0 }
        }
    }
}
