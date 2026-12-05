import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

/// Settings tab for Trakt OAuth (Device Code flow), real-time Scrobble, played-state push,
/// and bidirectional watched/playback progress sync.
public struct TraktSettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var trakt = TraktSyncManager.shared

    @State private var clientIdInput: String = ""
    @State private var clientSecretInput: String = ""
    @State private var didLoadCredentials: Bool = false
    @State private var showDisconnectConfirm: Bool = false

    private static let syncDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        return fmt
    }()

    private var subtleFill: Color {
        appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06)
    }

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trakt 同步")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text("自动记录播放进度、双向同步已看状态与断点续播（覆盖 Emby / Jellyfin / UHDNow 与离线下载）")
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            accountStatusCard
            appCredentialsCard
            if !trakt.isConnected {
                deviceAuthCard
            }
            syncOptionsCard
            if trakt.isConnected {
                syncSummaryCard
            }
        }
        .onAppear {
            if !didLoadCredentials {
                let creds = trakt.loadEditableAppCredentials()
                clientIdInput = creds.clientId
                clientSecretInput = creds.clientSecret
                didLoadCredentials = true
            }
        }
        .alert("断开 Trakt 账号？", isPresented: $showDisconnectConfirm) {
            Button("取消", role: .cancel) {}
            Button("断开连接", role: .destructive) {
                Task {
                    await trakt.disconnect()
                    appState.showToast("已断开 Trakt 账号连接", icon: "checkmark.circle.fill")
                }
            }
        } message: {
            Text("将撤销当前授权并清除本地同步缓存，已填写的 Client ID 与 Client Secret 会保留。")
        }
    }

    // MARK: - 1. Account Status Card

    private var accountStatusCard: some View {
        cardContainer(spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            trakt.isConnected
                                ? appState.accentColor.opacity(appState.isLightMode ? 0.16 : 0.24)
                                : subtleFill
                        )
                        .frame(width: 40, height: 40)
                    Image(systemName: trakt.isConnected ? "checkmark.seal.fill" : "arrow.triangle.2.circlepath")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(
                            trakt.isConnected
                                ? appState.accentColor
                                : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)
                        )
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(trakt.isConnected ? (trakt.displayName?.isEmpty == false ? trakt.displayName! : (trakt.username ?? "Trakt 已连接")) : "未连接 Trakt 账号")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        if trakt.isConnected && trakt.isVIP {
                            Text("VIP")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(appState.accentTextColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(appState.accentColor)
                                .clipShape(Capsule())
                        }
                    }
                    if trakt.isConnected, let user = trakt.username, !user.isEmpty {
                        Text("@\(user) · 令牌已使用 AES-256-GCM 加密保存在本地保险库")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    } else {
                        Text("填写 Trakt App 凭证后，使用 8 位设备激活码即可完成授权")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                }

                Spacer(minLength: 8)

                if trakt.isConnected {
                    Button {
                        showDisconnectConfirm = true
                    } label: {
                        Text("断开连接")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.red.opacity(0.9))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(appState.isLightMode ? 0.10 : 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 2. App Credentials Card

    private var appCredentialsCard: some View {
        cardContainer(spacing: 14) {
            HStack {
                Text("Trakt 应用凭证")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                Button {
                    if let url = URL(string: "https://trakt.tv/oauth/applications") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("创建 / 查看 Trakt App")
                        Image(systemName: "arrow.up.right.square")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(appState.accentColor)
                }
                .buttonStyle(.plain)
            }

            Text("在 trakt.tv/oauth/applications 新建应用（Redirect URI 填写 urn:ietf:wg:oauth:2.0:oob），将 Client ID 与 Client Secret 粘贴到下方。密钥仅以 AES-256-GCM 加密保存在本机。")
                .font(.system(size: 11.5))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

            VStack(alignment: .leading, spacing: 6) {
                Text("Client ID")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                TextField("粘贴 Trakt Client ID", text: $clientIdInput)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Client Secret")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                SecureField("粘贴 Trakt Client Secret", text: $clientSecretInput)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            HStack(spacing: 10) {
                Button {
                    let ok = trakt.saveAppCredentials(clientId: clientIdInput, clientSecret: clientSecretInput)
                    appState.showToast(
                        ok ? "Trakt 应用凭证已加密保存" : "保存 Trakt 凭证失败",
                        icon: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        isError: !ok
                    )
                } label: {
                    Text("保存凭证")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(subtleFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
                .disabled(clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || clientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
            }
        }
    }

    // MARK: - 3. Device OAuth Authorization Card

    private var deviceAuthCard: some View {
        cardContainer(spacing: 14) {
            Text("设备激活码授权（Device OAuth）")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            switch trakt.deviceAuthPhase {
            case .idle:
                Text("点击下方按钮生成 8 位一次性激活码，在浏览器打开 trakt.tv/activate 输入确认后自动完成登录。")
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                primaryActionButton(title: "获取激活码并授权", systemImage: "key.fill") {
                    trakt.startDeviceAuthorization(clientId: clientIdInput, clientSecret: clientSecretInput)
                }
                .disabled(clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || clientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            case .requestingCode:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在向 Trakt 请求设备激活码...")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }

            case .awaitingActivation(let userCode, let verificationURL, let expiresAt):
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 16) {
                        Text(userCode)
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .tracking(3)
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(appState.accentColor.opacity(0.45), lineWidth: 1)
                            )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("等待浏览器确认授权...")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            }
                            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                let remaining = max(0, Int(expiresAt.timeIntervalSince(context.date)))
                                let mins = remaining / 60
                                let secs = remaining % 60
                                Text(String(format: "剩余有效期 %02d:%02d", mins, secs))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        primaryActionButton(title: "复制激活码并打开 trakt.tv/activate", systemImage: "safari.fill") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(userCode, forType: .string)
                            appState.showToast("已复制激活码 \(userCode)", icon: "doc.on.doc.fill")
                            if let url = URL(string: verificationURL) {
                                NSWorkspace.shared.open(url)
                            }
                        }

                        Button {
                            trakt.cancelDeviceAuthorization()
                        } label: {
                            Text("取消")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(subtleFill)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

            case .finishing:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("授权已确认，正在拉取 Trakt 账号资料...")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    }
                    primaryActionButton(title: "重新获取激活码", systemImage: "arrow.clockwise") {
                        trakt.startDeviceAuthorization(clientId: clientIdInput, clientSecret: clientSecretInput)
                    }
                }
            }
        }
    }

    // MARK: - 4. Sync Options Card

    private var syncOptionsCard: some View {
        cardContainer(spacing: 14) {
            Text("同步行为")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            Toggle(isOn: $trakt.scrobbleEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("实时 Scrobble（播放 / 暂停 / 停止自动同步）")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("播放进度达到 80% 及以上时自动在 Trakt 标记为已观看并写入观影历史")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }

            Divider().opacity(0.12)

            Toggle(isOn: $trakt.syncPlayedEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步详情页“标记已看 / 未看”操作")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("在详情页手动切换已看/未看状态时，同步写入或移除 Trakt 观影记录")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }

            Divider().opacity(0.12)

            Toggle(isOn: $trakt.pullSyncEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("从 Trakt 拉取观影记录与断点进度（双向同步）")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("启动时自动同步 Trakt 已看列表与未看完断点，并在跨设备续播时优先合并最新进度")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }
        }
    }

    // MARK: - 5. Sync Summary Card

    private var syncSummaryCard: some View {
        cardContainer(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("云端同步状态")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    if let last = trakt.lastSyncDate {
                        Text("上次同步：\(Self.syncDateFormatter.string(from: last))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    } else {
                        Text("尚未执行过云端拉取同步")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                }
                Spacer()
                Button {
                    Task {
                        let ok = await trakt.pullSyncNow(force: true)
                        appState.showToast(
                            ok ? "Trakt 观影记录与断点已同步" : (trakt.lastSyncError ?? "Trakt 同步失败"),
                            icon: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                            isError: !ok
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if trakt.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(trakt.isSyncing ? "同步中..." : "立即同步")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(appState.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(trakt.isSyncing)
            }

            if let snap = trakt.snapshot {
                HStack(spacing: 12) {
                    statPill(title: "已看电影", value: "\(snap.watchedMovieCount)")
                    statPill(title: "已看剧集", value: "\(snap.watchedEpisodeCount) 集")
                    statPill(title: "断点进度", value: "\(snap.playbackProgressCount) 条")
                }
            }

            if let err = trakt.lastSyncError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.orange)
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }
        }
    }

    // MARK: - Helpers

    private func statPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func primaryActionButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
            }
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(appState.accentTextColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(appState.accentColor)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func cardContainer<Content: View>(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
            )
    }
}
