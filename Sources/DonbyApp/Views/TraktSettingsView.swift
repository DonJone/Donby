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
    @State private var isAdvancedExpanded: Bool = false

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
                Text("Trakt")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text("同步观影记录、已看状态与播放进度")
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            accountStatusCard
            syncOptionsCard
            if trakt.isConnected {
                syncSummaryCard
            }
            advancedCustomCredentialsCard
        }
        .onAppear {
            if !didLoadCredentials {
                let creds = trakt.loadEditableAppCredentials()
                clientIdInput = creds.clientId
                clientSecretInput = creds.clientSecret
                if trakt.authMode == .custom && (!creds.clientId.isEmpty || !creds.clientSecret.isEmpty) {
                    isAdvancedExpanded = true
                }
                didLoadCredentials = true
            }
        }
        .alert("断开 Trakt 连接？", isPresented: $showDisconnectConfirm) {
            Button("取消", role: .cancel) {}
            Button("断开连接", role: .destructive) {
                Task {
                    await trakt.disconnect()
                    appState.showToast("已断开 Trakt 连接", icon: "checkmark.circle.fill")
                }
            }
        } message: {
            Text("断开后将停止同步，并清除本地同步缓存。")
        }
    }

    // MARK: - 1. Account Status & Default One-Click Login Card

    private var accountStatusCard: some View {
        cardContainer(spacing: 14) {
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
                        Text(trakt.isConnected ? (trakt.displayName?.isEmpty == false ? trakt.displayName! : (trakt.username ?? "Trakt 已连接")) : "Trakt 账号")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        if trakt.isConnected && trakt.authMode == .custom {
                            Text("自定义凭证")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(subtleFill)
                                .clipShape(Capsule())
                        }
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
                        Text("@\(user)")
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    } else {
                        Text("登录以同步观影记录与播放进度")
                            .font(.system(size: 12))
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

            if !trakt.isConnected {
                Divider().opacity(0.12)
                oneClickAuthSection
            }
        }
    }

    @ViewBuilder
    private var oneClickAuthSection: some View {
        switch trakt.proxyAuthPhase {
        case .idle:
            HStack(spacing: 10) {
                primaryActionButton(title: "登录 Trakt", systemImage: "safari.fill") {
                    trakt.startProxyBrowserAuthorization()
                }
                Spacer()
            }

        case .authorizing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在等待浏览器授权...")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Spacer()
                secondaryCancelButton {
                    trakt.cancelProxyAuthorization()
                }
            }

        case .exchanging:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在完成登录...")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Spacer()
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
                primaryActionButton(title: "重新登录", systemImage: "arrow.clockwise") {
                    trakt.startProxyBrowserAuthorization()
                }
            }
        }
    }

    // MARK: - 2. Collapsible Advanced Custom Credentials & Device OAuth Card

    private var advancedCustomCredentialsCard: some View {
        cardContainer(spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isAdvancedExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .rotationEffect(.degrees(isAdvancedExpanded ? 90 : 0))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自定义应用凭证")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Text("高级选项，使用个人 Trakt 应用连接")
                            .font(.system(size: 11))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isAdvancedExpanded {
                Divider().opacity(0.12)
                customCredentialsBody
                if !trakt.isConnected {
                    Divider().opacity(0.12)
                    deviceAuthBody
                }
            }
        }
    }

    private var customCredentialsBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("应用凭证")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                Button {
                    if let url = URL(string: "https://trakt.tv/oauth/applications") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("管理 Trakt 应用")
                        Image(systemName: "arrow.up.right.square")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(appState.accentColor)
                }
                .buttonStyle(.plain)
            }

            Text("填写个人 Trakt 应用的 Client ID 与 Client Secret，仅保存在本机。")
                .font(.system(size: 11.5))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

            VStack(alignment: .leading, spacing: 6) {
                Text("Client ID")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                TextField("输入 Client ID", text: $clientIdInput)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Client Secret")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                SecureField("输入 Client Secret", text: $clientSecretInput)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            HStack(spacing: 10) {
                Button {
                    let ok = trakt.saveAppCredentials(clientId: clientIdInput, clientSecret: clientSecretInput)
                    appState.showToast(
                        ok ? "凭证已保存" : "保存失败",
                        icon: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        isError: !ok
                    )
                } label: {
                    Text("保存")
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

    // MARK: - Device OAuth Authorization Section (Inside Advanced)

    private var deviceAuthBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("激活码登录")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            switch trakt.deviceAuthPhase {
            case .idle:
                Text("生成 8 位激活码并在浏览器中确认授权。")
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                primaryActionButton(title: "获取激活码", systemImage: "key.fill") {
                    trakt.startDeviceAuthorization(clientId: clientIdInput, clientSecret: clientSecretInput)
                }
                .disabled(clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || clientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            case .requestingCode:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在获取激活码...")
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
            Text("同步选项")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

            Toggle(isOn: $trakt.scrobbleEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动记录播放进度")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("播放、暂停或看完时同步到 Trakt")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }

            Divider().opacity(0.12)

            Toggle(isOn: $trakt.syncPlayedEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步已看状态")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("手动标记已看或未看时同步更新")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }

            Divider().opacity(0.12)

            Toggle(isOn: $trakt.pullSyncEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步其他设备的观看进度")
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("启动时自动获取 Trakt 已看记录与续播进度")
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
                    Text("同步记录")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    if let last = trakt.lastSyncDate {
                        Text("上次同步：\(Self.syncDateFormatter.string(from: last))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    } else {
                        Text("尚未同步")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                }
                Spacer()
                Button {
                    Task {
                        let ok = await trakt.pullSyncNow(force: true)
                        appState.showToast(
                            ok ? "同步完成" : (trakt.lastSyncError ?? "同步失败"),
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
                    statPill(title: "继续观看", value: "\(snap.playbackProgressCount) 条")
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

    private func secondaryCancelButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("取消")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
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
