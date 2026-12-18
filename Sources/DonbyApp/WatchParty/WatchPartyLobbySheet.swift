import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

public struct WatchPartyLobbySheet: View {
    public enum LobbyTab: String, CaseIterable, Identifiable {
        case create
        case join
        public var id: String { rawValue }
    }

    public enum BackendChoice: String, CaseIterable, Identifiable {
        case universalRelay
        case jellyfinSyncPlay
        public var id: String { rawValue }
    }

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = WatchPartySessionManager.shared

    public let initialItem: EmbyItem?
    public let server: EmbyServerConfig?

    @State private var selectedTab: LobbyTab = .create
    @State private var selectedBackend: BackendChoice = .universalRelay
    @State private var controlMode: WatchPartyControlMode = WatchPartySettings.defaultControlMode
    @State private var displayName: String = WatchPartySettings.displayName ?? ""
    @State private var pauseOnBuffering: Bool = WatchPartySettings.pauseOnBuffering
    @State private var inviteInput: String = ""
    @State private var jellyfinRoomName: String = ""
    @State private var isLoadingGroups: Bool = false

    public init(initialItem: EmbyItem? = nil, server: EmbyServerConfig? = nil) {
        self.initialItem = initialItem
        self.server = server
    }

    private var effectiveJellyfinServer: EmbyServerConfig? {
        if let server, server.type == .jellyfin { return server }
        if let active = appState.activeServer, active.type == .jellyfin { return active }
        return appState.servers.first(where: { $0.type == .jellyfin && !$0.accessToken.isEmpty })
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerRow

            if let error = manager.lastError, !error.isEmpty {
                errorBanner(error)
            }

            tabPicker
            backendPicker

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
        .frame(width: 460)
        .background(DonbyGlassPalette.canvas(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.8)
        )
        .onAppear {
            manager.clearError()
            if displayName.isEmpty {
                displayName = WatchPartySettings.displayName ?? server?.username ?? NSFullUserName()
            }
            if jellyfinRoomName.isEmpty {
                jellyfinRoomName = initialItem?.name ?? L10n.t("watchparty.title", "观影房")
            }
        }
        .onChange(of: selectedBackend) { newValue in
            if newValue == .jellyfinSyncPlay && selectedTab == .join {
                Task { await refreshJellyfinGroups() }
            }
        }
        .onChange(of: selectedTab) { newValue in
            if newValue == .join && selectedBackend == .jellyfinSyncPlay {
                Task { await refreshJellyfinGroups() }
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("watchparty.title", "观影房"))
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(initialItem?.name ?? L10n.t("watchparty.subtitle", "与好友跨平台同步播放进度"))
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
            Button {
                manager.clearError()
            } label: {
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

    private var tabPicker: some View {
        HStack(spacing: 6) {
            segmentButton(
                title: L10n.t("watchparty.lobby.tab.create", "创建房间"),
                isSelected: selectedTab == .create
            ) {
                selectedTab = .create
            }
            segmentButton(
                title: L10n.t("watchparty.lobby.tab.join", "加入房间"),
                isSelected: selectedTab == .join
            ) {
                selectedTab = .join
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06))
        )
    }

    private var backendPicker: some View {
        HStack {
            Text(L10n.t("watchparty.lobby.backend", "同步后端"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Spacer()
            HStack(spacing: 6) {
                pillOption(
                    title: L10n.t("watchparty.lobby.backend.universal", "通用中继"),
                    isSelected: selectedBackend == .universalRelay
                ) {
                    selectedBackend = .universalRelay
                }
                pillOption(
                    title: L10n.t("watchparty.lobby.backend.jellyfin", "Jellyfin SyncPlay"),
                    isSelected: selectedBackend == .jellyfinSyncPlay
                ) {
                    selectedBackend = .jellyfinSyncPlay
                }
            }
        }
    }

    @ViewBuilder
    private var createSection: some View {
        if selectedBackend == .universalRelay {
            VStack(alignment: .leading, spacing: 12) {
                labeledField(L10n.t("watchparty.lobby.display_name", "显示昵称")) {
                    TextField(L10n.t("watchparty.lobby.display_name.placeholder", "输入你的昵称"), text: $displayName)
                        .donbyFlatTextField(isLight: appState.isLightMode)
                }

                HStack {
                    Text(L10n.t("watchparty.lobby.control_mode", "控制权限"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    HStack(spacing: 6) {
                        pillOption(
                            title: L10n.t("watchparty.lobby.control_mode.shared", "共同控制"),
                            isSelected: controlMode == .shared
                        ) {
                            controlMode = .shared
                        }
                        pillOption(
                            title: L10n.t("watchparty.lobby.control_mode.host_only", "仅房主"),
                            isSelected: controlMode == .hostOnly
                        ) {
                            controlMode = .hostOnly
                        }
                    }
                }

                Toggle(
                    L10n.t("watchparty.lobby.pause_on_buffering", "成员缓冲时自动暂停"),
                    isOn: $pauseOnBuffering
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12.5))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if effectiveJellyfinServer == nil {
                    jellyfinNoticeBanner
                } else {
                    labeledField(L10n.t("watchparty.lobby.room_name", "房间名称")) {
                        TextField(L10n.t("watchparty.lobby.room_name.placeholder", "输入 SyncPlay 房间名称"), text: $jellyfinRoomName)
                            .donbyFlatTextField(isLight: appState.isLightMode)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var joinSection: some View {
        if selectedBackend == .universalRelay {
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
                                inviteInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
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
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if effectiveJellyfinServer == nil {
                    jellyfinNoticeBanner
                } else {
                    HStack {
                        Text(L10n.t("watchparty.lobby.jellyfin.groups", "可用 SyncPlay 房间"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Spacer()
                        Button {
                            Task { await refreshJellyfinGroups() }
                        } label: {
                            HStack(spacing: 4) {
                                if isLoadingGroups {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                Text(L10n.t("watchparty.lobby.jellyfin.refresh", "刷新"))
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .donbyLiquidGlassCapsule()
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoadingGroups)
                    }

                    if manager.jellyfinGroups.isEmpty {
                        Text(L10n.t("watchparty.lobby.jellyfin.empty", "当前服务器暂无活跃 SyncPlay 房间"))
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .frame(maxWidth: .infinity, minHeight: 72, alignment: .center)
                            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(manager.jellyfinGroups) { group in
                                    jellyfinGroupRow(group)
                                }
                            }
                        }
                        .frame(maxHeight: 170)
                    }
                }
            }
        }
    }

    private func jellyfinGroupRow(_ group: JellyfinSyncPlayGroupSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name.isEmpty ? group.id : group.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)
                Text("\(L10n.f("watchparty.lobby.jellyfin.members_count", "%lld 人", Int(group.participants.count))) · \(group.state)")
                    .font(.system(size: 11))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            Spacer()
            Button {
                Task { await joinJellyfinGroup(group.id) }
            } label: {
                Text(L10n.t("watchparty.lobby.join_action", "加入房间"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(manager.isBusy)
        }
        .padding(10)
        .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
        )
    }

    private var jellyfinNoticeBanner: some View {
        Text(L10n.t("watchparty.lobby.jellyfin.requires_server", "请先连接到 Jellyfin 服务器以使用 SyncPlay"))
            .font(.system(size: 12))
            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var footerButtons: some View {
        HStack {
            Spacer()
            Button {
                dismiss()
            } label: {
                Text(L10n.t("watchparty.cancel", "取消"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            if !(selectedTab == .join && selectedBackend == .jellyfinSyncPlay) {
                Button {
                    Task { await submitPrimaryAction() }
                } label: {
                    HStack(spacing: 6) {
                        if manager.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        Text(selectedTab == .create
                             ? L10n.t("watchparty.lobby.create_action", "创建并进入")
                             : L10n.t("watchparty.lobby.join_action", "加入房间"))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 7)
                    .background(appState.accentColor)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isPrimaryDisabled)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var isPrimaryDisabled: Bool {
        if manager.isBusy { return true }
        if selectedBackend == .jellyfinSyncPlay {
            return effectiveJellyfinServer == nil
        }
        if selectedTab == .join {
            return WatchPartyInviteParser.parse(inviteInput) == nil
        }
        return false
    }

    private func submitPrimaryAction() async {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            WatchPartySettings.displayName = trimmedName
        }

        let succeeded: Bool
        switch (selectedTab, selectedBackend) {
        case (.create, .universalRelay):
            let media = initialItem.map { buildDescriptor(item: $0, server: server) }
            succeeded = await manager.createUniversalRoom(
                media: media,
                displayName: trimmedName,
                controlMode: controlMode,
                pauseOnBuffering: pauseOnBuffering
            )
            if succeeded, let invite = manager.activeSnapshot?.inviteCode, !invite.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(invite, forType: .string)
                appState.showToast(
                    L10n.f("watchparty.toast.code_copied", "已复制邀请码 %@", invite),
                    icon: "doc.on.doc.fill"
                )
            }
        case (.join, .universalRelay):
            succeeded = await manager.joinUniversalRoom(
                inviteCode: inviteInput,
                displayName: trimmedName
            )
        case (.create, .jellyfinSyncPlay):
            guard let jfServer = effectiveJellyfinServer else { return }
            let roomName = jellyfinRoomName.trimmingCharacters(in: .whitespacesAndNewlines)
            succeeded = await manager.createJellyfinGroup(
                name: roomName.isEmpty ? L10n.t("watchparty.title", "观影房") : roomName,
                server: jfServer,
                accessToken: jfServer.accessToken,
                userId: jfServer.userId,
                deviceId: EmbyClient.shared.deviceId,
                item: initialItem
            )
        case (.join, .jellyfinSyncPlay):
            succeeded = false
        }

        if succeeded {
            if let initialItem {
                let targetServer = server ?? effectiveJellyfinServer
                Task {
                    await appState.startPlayback(item: initialItem, serverOverride: targetServer)
                }
            }
            dismiss()
        }
    }

    private func refreshJellyfinGroups() async {
        guard let jfServer = effectiveJellyfinServer, !isLoadingGroups else { return }
        isLoadingGroups = true
        defer { isLoadingGroups = false }
        await manager.listJellyfinGroups(
            server: jfServer,
            accessToken: jfServer.accessToken,
            userId: jfServer.userId,
            deviceId: EmbyClient.shared.deviceId
        )
    }

    private func joinJellyfinGroup(_ groupId: String) async {
        guard let jfServer = effectiveJellyfinServer else { return }
        let ok = await manager.joinJellyfinGroup(
            groupId: groupId,
            server: jfServer,
            accessToken: jfServer.accessToken,
            userId: jfServer.userId,
            deviceId: EmbyClient.shared.deviceId
        )
        if ok {
            dismiss()
        }
    }

    private func buildDescriptor(item: EmbyItem, server: EmbyServerConfig?) -> WatchPartyMediaDescriptor {
        let filename = item.path.flatMap { URL(fileURLWithPath: $0).lastPathComponent }
        return WatchPartyMediaDescriptor(
            serverFingerprint: server.flatMap { WatchPartyMediaDescriptor.normalizeServerFingerprint($0.activeBaseURL) },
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
}
