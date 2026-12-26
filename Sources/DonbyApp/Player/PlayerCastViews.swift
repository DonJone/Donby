import SwiftUI
import AppKit
import AVKit
import DonbyCore
import DonbyNetwork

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
        let isMonochrome = (accentTint == .white)
        let activeForeground: Color = isMonochrome ? Color(white: 0.08) : .white
        let activeFill: Color = isMonochrome
            ? Color.white.opacity(isHovered ? 0.96 : 0.88)
            : accentTint.opacity(isHovered ? 0.90 : 0.80)

        Button {
            showPicker.toggle()
            onInteraction()
        } label: {
            HStack(spacing: 5) {
                if isActive {
                    Circle()
                        .fill(activeForeground)
                        .frame(width: 5.5, height: 5.5)
                }
                Image(systemName: "airplayvideo")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(isActive ? activeDeviceLabel : L10n.t("player.cast.button.title", "投屏"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: isActive ? 104 : nil)
            }
            .foregroundStyle(isActive ? activeForeground : .white.opacity(isHovered ? 0.96 : 0.78))
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(isActive
                        ? activeFill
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

    private var isMonochrome: Bool { accentTint == .white }

    var body: some View {
        DonbyPanelShell(
            title: L10n.t("player.cast.popover.title", "局域网投屏"),
            width: 336,
            padding: 18,
            spacing: 14,
            showsBorder: false
        ) {
            HStack(spacing: 8) {
                if castController.isDiscovering {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .tint(.white.opacity(0.68))
                }
                DonbyPanelIconButton(
                    systemImage: "arrow.clockwise",
                    help: L10n.t("player.cast.popover.refresh", "重新扫描局域网设备"),
                    isSpinning: isRefreshSpinning,
                    isDisabled: isRefreshSpinning,
                    action: triggerRefresh
                )
            }
        } content: {
            DonbyPanelSegmentedControl(
                options: CastDeliveryMode.allCases,
                selection: castController.deliveryMode,
                title: { $0.displayTitle },
                onSelect: onSwitchDeliveryMode
            )

            if let errorMessage = castController.lastError, !errorMessage.isEmpty {
                DonbyPanelBanner(errorMessage, tone: .error)
            }

            deviceListSection
            footerSection
        }
        .preferredColorScheme(.dark)
        .onAppear { castController.startDiscovery() }
        .onDisappear {
            if !castController.isCastingActive { castController.stopDiscovery() }
        }
    }

    private var deviceListSection: some View {
        DonbyPanelCard(spacing: 8) {
            DonbyPanelSectionHeader(
                L10n.t("player.cast.popover.devices", "可用设备"),
                systemImage: "tv",
                count: castController.discoveredDevices.isEmpty ? nil : castController.discoveredDevices.count
            )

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
                    VStack(spacing: 5) {
                        ForEach(castController.discoveredDevices, id: \.id) { device in
                            let isActive = castController.activeDevice?.id == device.id && castController.isCastingActive
                            let isBusy = isActive && isPhaseTransitioning(castController.phase)
                            DonbyPanelOptionRow(
                                title: device.name,
                                subtitle: device.model ?? device.host,
                                isSelected: isActive,
                                accentTint: accentTint,
                                isMonochrome: isMonochrome,
                                action: {
                                    if isActive { onStopCasting() } else { onSelectDevice(device) }
                                }
                            ) {
                                Image(systemName: deviceIconName(device))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(isActive ? accentTint : .white.opacity(0.82))
                                    .frame(width: 28, height: 28)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isActive ? Color.white.opacity(0.16) : Color.white.opacity(0.07))
                                    )
                            } trailing: {
                                HStack(spacing: 6) {
                                    DonbyPanelBadge(device.protocolBadge, style: .subtle)
                                    if isBusy {
                                        ProgressView().controlSize(.mini).tint(.white.opacity(0.85))
                                    } else if isActive {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(accentTint)
                                    }
                                }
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
            HStack(spacing: 10) {
                AirPlayRoutePickerRepresentable(player: castController.airPlayV2Player)
                    .frame(width: 26, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                    )
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(L10n.t("player.cast.popover.system_airplay2", "系统 AirPlay 2 选择器 (Apple TV)"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .lineLimit(1)
                    Text("Apple TV / HomePod")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: DonbyPanelTokens.cardRadius, style: .continuous)
                    .fill(DonbyPanelTokens.cardFill)
            )

            if castController.isCastingActive {
                DonbyPanelActionButton(
                    L10n.t("player.cast.popover.disconnect_resume", "断开并切回本机"),
                    systemImage: "play.laptopcomputer",
                    role: .secondary,
                    accentTint: accentTint,
                    isMonochrome: isMonochrome,
                    fullWidth: true,
                    action: onStopCasting
                )
            }
        }
    }

    private func deviceIconName(_ device: CastDevice) -> String {
        switch device.protocolKind {
        case .airPlayV2: return "appletv"
        case .airPlayV1: return "airplayvideo"
        case .dlna: return "tv"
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

    private var isMonochrome: Bool { accentTint == .white }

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
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DonbyPanelTokens.cardFill)
        )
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
                    .foregroundStyle(DonbyPanelTokens.semanticError)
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
            DonbyPanelMenuButton(
                title: castController.deliveryMode.displayTitle,
                systemImage: "slider.horizontal.3",
                isHighlighted: false,
                accentTint: accentTint,
                isMonochrome: isMonochrome,
                fullWidth: false
            ) {
                ForEach(CastDeliveryMode.allCases, id: \.self) { mode in
                    Toggle(
                        mode.displayTitle,
                        isOn: Binding(
                            get: { castController.deliveryMode == mode },
                            set: { _ in onSwitchDeliveryMode(mode) }
                        )
                    )
                }
            }

            DonbyPanelActionButton(
                L10n.t("player.cast.stage.resume_local", "切回本机播放"),
                systemImage: "play.laptopcomputer",
                role: .primary,
                accentTint: accentTint,
                isMonochrome: isMonochrome,
                action: onResumeLocally
            )

            DonbyPanelActionButton(
                L10n.t("player.cast.stage.disconnect", "断开投屏"),
                systemImage: "xmark.circle",
                role: .secondary,
                accentTint: accentTint,
                isMonochrome: isMonochrome,
                action: onStopCasting
            )
        }
    }
}
