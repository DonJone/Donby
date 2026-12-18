import SwiftUI
import DonbyCore
import DonbyNetwork

public struct WatchPartySettingsSection: View {
    @EnvironmentObject var appState: AppState

    @State private var customRelayURL: String = WatchPartySettings.customRelayURL ?? ""
    @State private var displayName: String = WatchPartySettings.displayName ?? ""
    @State private var defaultControlMode: WatchPartyControlMode = WatchPartySettings.defaultControlMode
    @State private var pauseOnBuffering: Bool = WatchPartySettings.pauseOnBuffering
    @State private var preferJellyfinNative: Bool = WatchPartySettings.preferJellyfinSyncPlay
    @State private var isAdvancedExpanded: Bool = false

    @State private var isTestingRelay: Bool = false
    @State private var healthResultMessage: String? = nil
    @State private var healthResultSucceeded: Bool = false

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("watchparty.settings.title", "观影房"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(L10n.t("watchparty.settings.subtitle", "和朋友一起实时同步观看，支持聊天与进度同步"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.t("watchparty.settings.display_name", "默认昵称"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                TextField(
                    WatchPartySettings.resolveDisplayName(
                        savedName: nil,
                        serverUsername: appState.activeServer?.username,
                        guestFallback: L10n.t("watchparty.settings.guest_fallback", "访客")
                    ),
                    text: $displayName
                )
                .donbyFlatTextField(isLight: appState.isLightMode)
                .onChange(of: displayName) { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    WatchPartySettings.displayName = trimmed.isEmpty ? nil : trimmed
                }
            }

            HStack {
                Text(L10n.t("watchparty.settings.default_control_mode", "默认控制权限"))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                Picker("", selection: $defaultControlMode) {
                    Text(L10n.t("watchparty.lobby.control_mode.shared", "共同控制"))
                        .tag(WatchPartyControlMode.shared)
                    Text(L10n.t("watchparty.lobby.control_mode.host_only", "仅房主"))
                        .tag(WatchPartyControlMode.hostOnly)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
                .onChange(of: defaultControlMode) { newValue in
                    WatchPartySettings.defaultControlMode = newValue
                }
            }

            Toggle(
                L10n.t("watchparty.settings.pause_on_buffering", "成员缓冲时自动暂停"),
                isOn: $pauseOnBuffering
            )
            .font(.system(size: 13))
            .onChange(of: pauseOnBuffering) { newValue in
                WatchPartySettings.pauseOnBuffering = newValue
            }

            DisclosureGroup(L10n.t("watchparty.settings.advanced_title", "高级设置"), isExpanded: $isAdvancedExpanded) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("watchparty.settings.default_relay", "默认中继地址"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        Text(WatchPartySettings.defaultRelayURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .textSelection(.enabled)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("watchparty.settings.custom_relay", "自定义中继地址"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        HStack(spacing: 8) {
                            TextField(
                                L10n.t("watchparty.settings.custom_relay.placeholder", "留空以使用默认中继"),
                                text: $customRelayURL
                            )
                            .font(.system(size: 12.5, design: .monospaced))
                            .donbyFlatTextField(isLight: appState.isLightMode)
                            .onChange(of: customRelayURL) { newValue in
                                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                WatchPartySettings.customRelayURL = trimmed.isEmpty ? nil : trimmed
                            }

                            Button {
                                Task { await testRelayConnection() }
                            } label: {
                                HStack(spacing: 5) {
                                    if isTestingRelay {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(isTestingRelay
                                         ? L10n.t("watchparty.settings.testing", "测试中…")
                                         : L10n.t("watchparty.settings.test_connection", "测试连接"))
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(minHeight: 26)
                                .donbyLiquidGlassCapsule()
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isTestingRelay)
                        }

                        if let healthResultMessage {
                            Text(healthResultMessage)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(healthResultSucceeded ? Color.green : Color.red)
                        }
                    }

                    Toggle(
                        L10n.t("watchparty.settings.jellyfin_native_toggle", "优先使用 Jellyfin 原生 SyncPlay"),
                        isOn: $preferJellyfinNative
                    )
                    .font(.system(size: 13))
                    .onChange(of: preferJellyfinNative) { newValue in
                        WatchPartySettings.preferJellyfinSyncPlay = newValue
                    }
                    Text(L10n.t("watchparty.settings.jellyfin_native_hint", "仅对原生 Jellyfin 服务器生效，其余情况自动使用通用中继"))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                .padding(.top, 10)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
        )
    }

    private func testRelayConnection() async {
        guard !isTestingRelay else { return }
        isTestingRelay = true
        healthResultMessage = nil
        defer { isTestingRelay = false }

        let targetURL = WatchPartySettings.effectiveRelayURL
        do {
            let result = try await WatchPartyRelayClient.checkHealth(relayURL: targetURL)
            healthResultSucceeded = result.ok
            if result.ok {
                healthResultMessage = "\(L10n.t("watchparty.settings.test_ok", "连接正常")) (\(result.runtime), \(result.latencyMs) ms)"
            } else {
                healthResultMessage = L10n.t("watchparty.settings.test_failed", "连接失败")
            }
        } catch {
            healthResultSucceeded = false
            healthResultMessage = "\(L10n.t("watchparty.settings.test_failed", "连接失败")): \(error.localizedDescription)"
        }
    }
}
