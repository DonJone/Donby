import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

public struct WatchPartyLobbySheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = WatchPartySessionManager.shared

    public let initialItem: EmbyItem?
    public let server: EmbyServerConfig?

    @State private var selectedTab: WatchPartyLobbyTab = .create
    @State private var controlMode: WatchPartyControlMode = WatchPartySettings.defaultControlMode
    @State private var displayName: String = ""
    @State private var pauseOnBuffering: Bool = WatchPartySettings.pauseOnBuffering
    @State private var inviteInput: String = ""
    @State private var isJellyfinServer: Bool = false
    @State private var detectedClipboardInvite: (roomCode: String, joinToken: String)? = nil
    @State private var dismissedDetectedInvite: Bool = false
    @State private var inviteJustCopied: Bool = false
    @State private var selfCopiedInviteText: String? = nil

    public init(initialItem: EmbyItem? = nil, server: EmbyServerConfig? = nil) {
        self.initialItem = initialItem
        self.server = server
    }

    private var effectiveServer: EmbyServerConfig? {
        server ?? manager.lobbyContextServer ?? appState.activeServer
    }

    private var effectiveItem: EmbyItem? {
        initialItem ?? manager.lobbyContextItem
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerRow

            if let error = manager.lastError, !error.isEmpty {
                errorBanner(error)
            }

            if selectedTab == .join, let detected = detectedClipboardInvite, !dismissedDetectedInvite {
                detectedInviteBanner(detected)
            }

            tabPicker

            Group {
                if selectedTab == .create {
                    createSection
                } else {
                    joinSection
                }
            }

            footerButtons
        }
        .padding(22)
        .frame(width: 440)
        .background(DonbyWindowBackdrop(style: appState.surfaceStyle, role: .sheet))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.cardBorder(for: appState.surfaceStyle), lineWidth: 0.8)
        )
        .onAppear {
            manager.clearError()
            selectedTab = manager.lobbyInitialTab
            if let prefill = manager.lobbyPrefillInvite, !prefill.isEmpty {
                inviteInput = prefill
                selectedTab = .join
            }
            displayName = WatchPartySettings.resolveDisplayName(
                savedName: WatchPartySettings.displayName,
                serverUsername: effectiveServer?.username,
                guestFallback: L10n.t("watchparty.settings.guest_fallback", "Guest")
            )
            if let srv = effectiveServer {
                Task {
                    let verified = await JellyfinSyncPlayClient.detectIsJellyfinServer(server: srv)
                    isJellyfinServer = WatchPartySettings.preferJellyfinSyncPlay && verified
                }
            }
            refreshClipboardDetection()
        }
        .onChange(of: selectedTab) { newValue in
            if newValue == .join { refreshClipboardDetection() }
        }
    }

    private func refreshClipboardDetection() {
        guard let pasted = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty,
              pasted != selfCopiedInviteText,
              let parsed = WatchPartyInviteParser.parse(pasted) else {
            detectedClipboardInvite = nil
            return
        }
        if manager.isInRoom, let ownCode = manager.activeSnapshot?.roomCode, ownCode == parsed.roomCode {
            detectedClipboardInvite = nil
            return
        }
        detectedClipboardInvite = parsed
        dismissedDetectedInvite = false
    }

    private var headerRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("watchparty.entry.watch_together", "Watch Together"))
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(effectiveItem?.name ?? L10n.t("watchparty.subtitle", "与好友跨平台同步播放进度"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    .lineLimit(1)
            }
            Spacer()
            ToolbarVectorButton(tooltip: L10n.t("watchparty.close", "关闭"), action: { dismiss() }) { hovered in
                let col = appState.isLightMode
                    ? (hovered ? Color.black : Color(white: 0.35))
                    : (hovered ? .white : Color(white: 0.72))
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(col)
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { manager.clearError() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.red.opacity(0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.09))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func detectedInviteBanner(_ invite: (roomCode: String, joinToken: String)) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "link.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(appState.accentColor)
            Text(L10n.t("watchparty.lobby.detected_invite_title", "Invite detected in clipboard"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Spacer()
            Button {
                inviteInput = "\(invite.roomCode):\(invite.joinToken)"
                Task { await submitPrimaryAction() }
            } label: {
                Text(L10n.t("watchparty.lobby.detected_invite_join", "Join Now"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            Button { dismissedDetectedInvite = true } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(appState.accentColor.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var tabPicker: some View {
        HStack(spacing: 6) {
            segmentButton(
                title: L10n.t("watchparty.lobby.tab.create", "创建房间"),
                isSelected: selectedTab == .create
            ) { selectedTab = .create }
            segmentButton(
                title: L10n.t("watchparty.lobby.tab.join", "加入房间"),
                isSelected: selectedTab == .join
            ) { selectedTab = .join }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06))
        )
    }

    @ViewBuilder
    private var createSection: some View {
        if inviteJustCopied {
            roomCreatedState
        } else {
            VStack(alignment: .leading, spacing: 12) {
                labeledField(L10n.t("watchparty.lobby.display_name", "显示昵称")) {
                    TextField(L10n.t("watchparty.lobby.display_name.placeholder", "输入你的昵称"), text: $displayName)
                        .donbyFlatTextField(isLight: appState.isLightMode)
                }

                if !isJellyfinServer {
                    HStack {
                        Text(L10n.t("watchparty.lobby.control_mode", "控制权限"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Spacer()
                        HStack(spacing: 6) {
                            pillOption(title: L10n.t("watchparty.lobby.control_mode.shared", "共同控制"), isSelected: controlMode == .shared) {
                                controlMode = .shared
                            }
                            pillOption(title: L10n.t("watchparty.lobby.control_mode.host_only", "仅房主"), isSelected: controlMode == .hostOnly) {
                                controlMode = .hostOnly
                            }
                        }
                    }

                    Toggle(L10n.t("watchparty.lobby.pause_on_buffering", "成员缓冲时自动暂停"), isOn: $pauseOnBuffering)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.system(size: 12.5))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                } else {
                    Text(L10n.t("watchparty.lobby.jellyfin_native_hint", "播放权限与缓冲策略由 Jellyfin SyncPlay 服务端管理"))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
            }
        }
    }

    private var roomCreatedState: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(L10n.t("watchparty.lobby.created_hint", "房间已创建，邀请链接已复制到剪贴板"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            if let invite = manager.shareableInviteText ?? manager.shareableDeepLink {
                Text(invite)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06)))
            }
            Button {
                if let invite = manager.shareableInviteText ?? manager.shareableDeepLink {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invite, forType: .string)
                    selfCopiedInviteText = invite
                }
            } label: {
                Text(L10n.t("watchparty.lobby.copy_again", "再次复制邀请"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var joinSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            labeledField(L10n.t("watchparty.lobby.display_name", "显示昵称")) {
                TextField(L10n.t("watchparty.lobby.display_name.placeholder", "输入你的昵称"), text: $displayName)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            labeledField(L10n.t("watchparty.lobby.invite_code", "邀请码或链接")) {
                HStack(spacing: 8) {
                    TextField(
                        L10n.t("watchparty.lobby.invite_code.placeholder", "输入房间邀请码或粘贴分享链接"),
                        text: $inviteInput
                    )
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .donbyFlatTextField(isLight: appState.isLightMode)
                    .onSubmit { Task { await submitPrimaryAction() } }

                    Button {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            let trimmedPaste = str.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let parsed = WatchPartyInviteParser.parse(trimmedPaste) {
                                inviteInput = "\(parsed.roomCode):\(parsed.joinToken)"
                            } else {
                                inviteInput = trimmedPaste
                            }
                        }
                    } label: {
                        Text(L10n.t("watchparty.paste", "粘贴"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .donbyLiquidGlassCapsule()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func submitPrimaryAction() async {
        if selectedTab == .create && inviteJustCopied {
            dismiss()
            return
        }
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            WatchPartySettings.displayName = trimmedName
        }

        switch selectedTab {
        case .create:
            if isJellyfinServer, let jfServer = effectiveServer {
                let succeeded = await manager.createJellyfinGroup(
                    name: effectiveItem?.name ?? L10n.t("watchparty.title", "观影房"),
                    server: jfServer,
                    accessToken: jfServer.accessToken,
                    userId: jfServer.userId,
                    deviceId: EmbyClient.shared.deviceId,
                    item: effectiveItem
                )
                guard succeeded else { return }
                manager.bindAppState(appState)
                manager.showTransientToast(L10n.t("watchparty.toast.jellyfin_created", "已创建 Jellyfin SyncPlay 房间，好友可在 SyncPlay 中加入"))
                if !manager.isPlayerDriverBound, let effectiveItem {
                    Task { await appState.startPlayback(item: effectiveItem, serverOverride: effectiveServer) }
                }
                dismiss()
            } else {
                let media = effectiveItem.map { buildDescriptor(item: $0, server: effectiveServer) }
                let succeeded = await manager.createUniversalRoom(
                    media: media,
                    displayName: trimmedName,
                    controlMode: controlMode,
                    pauseOnBuffering: pauseOnBuffering
                )
                guard succeeded else { return }
                manager.bindAppState(appState)
                if let invite = manager.shareableInviteText ?? manager.shareableDeepLink {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invite, forType: .string)
                    selfCopiedInviteText = invite
                }
                if manager.isPlayerDriverBound {
                    manager.syncBoundPlayerSnapshotToNewRoom()
                    manager.showTransientToast(L10n.t("watchparty.toast.room_created_copied", "房间已创建，邀请链接已复制"))
                    dismiss()
                } else if let effectiveItem {
                    manager.showTransientToast(L10n.t("watchparty.toast.room_created_copied", "房间已创建，邀请链接已复制"))
                    dismiss()
                    Task { await appState.startPlayback(item: effectiveItem, serverOverride: effectiveServer) }
                } else {
                    withAnimation { inviteJustCopied = true }
                }
            }
        case .join:
            let succeeded = await manager.joinUniversalRoom(inviteCode: inviteInput, displayName: trimmedName)
            guard succeeded else { return }
            manager.bindAppState(appState)
            dismiss()
        }
    }

    private func buildDescriptor(item: EmbyItem, server: EmbyServerConfig?) -> WatchPartyMediaDescriptor {
        let filename = item.path.flatMap { URL(fileURLWithPath: $0).lastPathComponent }
        return WatchPartyMediaDescriptor(
            serverFingerprint: server.map { WatchPartyMediaMatcher.stableServerFingerprint(for: $0) },
            itemId: item.id,
            providerIds: WatchPartyMediaDescriptor.normalizedProviderIds(item.providerIds),
            seriesName: item.seriesName,
            seasonNumber: item.parentIndexNumber,
            episodeNumber: item.indexNumber,
            title: item.name,
            runtimeTicks: item.runTimeTicks,
            localFilename: filename
        )
    }

    private func segmentButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? appState.accentColor : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func pillOption(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(
                        isSelected
                            ? appState.accentColor
                            : (appState.isLightMode ? Color.black.opacity(0.06) : Color.white.opacity(0.08))
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            content()
        }
    }

    private var footerButtons: some View {
        HStack {
            Spacer()
            Button {
                Task { await submitPrimaryAction() }
            } label: {
                Text(selectedTab == .create && inviteJustCopied
                     ? L10n.t("watchparty.lobby.done", "完成")
                     : (selectedTab == .create ? L10n.t("watchparty.lobby.create_action", "创建并进入") : L10n.t("watchparty.lobby.join_action", "加入房间")))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(manager.isBusy || (selectedTab == .join && inviteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
    }
}
