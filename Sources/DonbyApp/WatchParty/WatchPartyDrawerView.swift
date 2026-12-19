import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

public struct WatchPartyDrawerView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject public var manager: WatchPartySessionManager
    public let onDismiss: () -> Void

    @State private var copiedInviteRecently: Bool = false
    @State private var pendingKickMember: WatchPartyMember?
    @State private var pendingTransferMember: WatchPartyMember?

    public init(
        manager: WatchPartySessionManager,
        onDismiss: @escaping () -> Void
    ) {
        self.manager = manager
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = manager.lastError, !error.isEmpty {
                errorBanner(error)
            }

            if let snapshot = manager.activeSnapshot {
                roomHeaderCard(snapshot)
                if snapshot.isHost && snapshot.backend == .universalRelay {
                    hostControlsCard(snapshot)
                }
                membersCard(snapshot)
                syncControlsCard(snapshot)
                if snapshot.backend == .universalRelay {
                    PlayerDrawerGlassCard {
                        WatchPartyChatPanel(manager: manager)
                    }
                } else {
                    PlayerDrawerGlassCard {
                        Text(L10n.t("watchparty.drawer.chat_unsupported_jellyfin", "Jellyfin SyncPlay 暂不支持房间聊天"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                PlayerDrawerGlassCard {
                    Text(L10n.t("watchparty.drawer.empty", "当前未加入观影房"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 16)
                }
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(3)
            Spacer()
            Button {
                manager.clearError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.red.opacity(0.22))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.40), lineWidth: 0.65)
        )
    }

    private func roomHeaderCard(_ snapshot: WatchPartyRoomSnapshot) -> some View {
        PlayerDrawerGlassCard {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(localizedConnectionState)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Text(snapshot.isHost
                     ? L10n.t("watchparty.drawer.role.host", "房主")
                     : L10n.t("watchparty.drawer.role.member", "成员"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(snapshot.isHost ? appState.accentColor.opacity(0.65) : Color.white.opacity(0.14))
                    )
            }

            HStack(spacing: 8) {
                Text(snapshot.media?.title ?? L10n.t("watchparty.drawer.waiting_media", "等待房主选择影片"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if !snapshot.isHost, snapshot.media != nil {
                    Button {
                        manager.reopenManualMatch()
                    } label: {
                        Text(L10n.t("watchparty.drawer.rematch_media", "重新匹配"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
            }

            if !snapshot.inviteCode.isEmpty {
                HStack(spacing: 8) {
                    Text(snapshot.inviteCode)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        copyInvite(manager.shareableInviteText ?? manager.shareableDeepLink ?? snapshot.inviteCode)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedInviteRecently ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(copiedInviteRecently
                                 ? L10n.t("watchparty.copied", "已复制")
                                 : L10n.t("watchparty.copy_code", "复制邀请码"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                Task {
                    await manager.leaveOrEndRoom()
                    onDismiss()
                }
            } label: {
                Text(snapshot.isHost
                     ? L10n.t("watchparty.drawer.end", "结束房间")
                     : L10n.t("watchparty.drawer.leave", "离开房间"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(snapshot.isHost ? Color.red : Color.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(snapshot.isHost ? Color.red.opacity(0.18) : Color.white.opacity(0.10))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private func hostControlsCard(_ snapshot: WatchPartyRoomSnapshot) -> some View {
        PlayerDrawerGlassCard {
            Text(L10n.t("watchparty.drawer.host_controls", "房主控制"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            HStack(spacing: 6) {
                controlModePill(
                    title: L10n.t("watchparty.lobby.control_mode.shared", "共同控制"),
                    mode: .shared,
                    current: snapshot.controlMode
                )
                controlModePill(
                    title: L10n.t("watchparty.lobby.control_mode.host_only", "仅房主"),
                    mode: .hostOnly,
                    current: snapshot.controlMode
                )
            }

            HStack {
                Toggle(
                    L10n.t("watchparty.lobby.pause_on_buffering", "成员缓冲时自动暂停"),
                    isOn: Binding(
                        get: { snapshot.pauseOnMemberBuffering },
                        set: { newValue in
                            Task { await manager.setPauseOnBuffering(newValue) }
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.88))
            }

            Button {
                Task { await manager.setLocked(!snapshot.isLocked) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: snapshot.isLocked ? "lock.open.fill" : "lock.fill")
                        .font(.system(size: 11))
                    Text(snapshot.isLocked
                         ? L10n.t("watchparty.drawer.unlock_room", "解锁房间")
                         : L10n.t("watchparty.drawer.lock_room", "锁定房间"))
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(snapshot.isLocked ? Color.orange.opacity(0.35) : Color.white.opacity(0.10))
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private func controlModePill(
        title: String,
        mode: WatchPartyControlMode,
        current: WatchPartyControlMode
    ) -> some View {
        let isSelected = (mode == current)
        return Button {
            guard !isSelected else { return }
            Task { await manager.setControlMode(mode) }
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? appState.accentColor.opacity(0.75) : Color.white.opacity(0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func membersCard(_ snapshot: WatchPartyRoomSnapshot) -> some View {
        PlayerDrawerGlassCard {
            Text(L10n.f("watchparty.drawer.members_header", "成员 (%lld)", Int(snapshot.members.count)))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(snapshot.members) { member in
                        memberRow(member, snapshot: snapshot)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    @ViewBuilder
    private func memberRow(_ member: WatchPartyMember, snapshot: WatchPartyRoomSnapshot) -> some View {
        let isHostMember = (member.id == snapshot.hostMemberId)
        let isDifferentMedia: Bool = {
            guard let mk = member.mediaKey, !mk.isEmpty else { return false }
            return mk != snapshot.media?.canonicalMediaKey
        }()
        HStack(spacing: 8) {
            Circle()
                .fill(member.isConnected ? (member.isBuffering ? Color.orange : Color.green) : Color.gray)
                .frame(width: 6.5, height: 6.5)

            Text(member.displayName)
                .font(.system(size: 12, weight: isHostMember ? .bold : .medium))
                .foregroundStyle(.white)
                .lineLimit(1)

            if isHostMember {
                Image(systemName: "crown.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.yellow)
            }

            if isDifferentMedia {
                Text(L10n.t("watchparty.member.different_media", "观看内容不同"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.orange.opacity(0.55)))
                if member.id == snapshot.localMemberId {
                    Button {
                        manager.reopenManualMatch()
                    } label: {
                        Text(L10n.t("watchparty.drawer.rematch_media", "重新匹配"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()

            Text(memberStatusText(member))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.62))

            if snapshot.isHost && member.id != snapshot.localMemberId && snapshot.backend == .universalRelay {
                Menu {
                    Button(L10n.t("watchparty.drawer.transfer_host", "移交房主")) {
                        pendingTransferMember = member
                    }
                    Button(L10n.t("watchparty.drawer.kick_member", "移出房间"), role: .destructive) {
                        pendingKickMember = member
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            }
        }
        .padding(.vertical, 2)
        .confirmationDialog(
            L10n.t("watchparty.member.kick_confirm_title", "移出成员？"),
            isPresented: Binding(
                get: { pendingKickMember?.id == member.id },
                set: { if !$0 { pendingKickMember = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.t("watchparty.member.kick_confirm_action", "移出房间"), role: .destructive) {
                Task { await manager.kickMember(member.id) }
                pendingKickMember = nil
            }
            Button(L10n.t("watchparty.cancel", "取消"), role: .cancel) { pendingKickMember = nil }
        }
        .confirmationDialog(
            L10n.t("watchparty.member.transfer_confirm_title", "移交房主？"),
            isPresented: Binding(
                get: { pendingTransferMember?.id == member.id },
                set: { if !$0 { pendingTransferMember = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.t("watchparty.member.transfer_confirm_action", "移交房主")) {
                Task { await manager.transferHost(to: member.id) }
                pendingTransferMember = nil
            }
            Button(L10n.t("watchparty.cancel", "取消"), role: .cancel) { pendingTransferMember = nil }
        }
    }

    private func syncControlsCard(_ snapshot: WatchPartyRoomSnapshot) -> some View {
        PlayerDrawerGlassCard {
            HStack {
                Text(L10n.t("watchparty.drawer.sync_section", "同步调整"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
                WatchPartyDriftTelemetryRow(telemetryStore: manager.telemetryStore)
            }

            if !manager.bufferingMemberNames.isEmpty && snapshot.isHost {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(String(format: L10n.t("watchparty.buffering.waiting_for", "等待 %@ 缓冲中…"), manager.bufferingMemberNames.joined(separator: ", ")))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                    Spacer()
                    Button {
                        manager.resumeAnyway()
                    } label: {
                        Text(L10n.t("watchparty.buffering.resume_anyway", "仍要继续"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.14)))
            }

            HStack(spacing: 8) {
                Text(L10n.t("watchparty.drawer.personal_offset", "个人偏移"))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        let next = max(-10.0, (manager.personalOffsetSeconds - 0.5).roundedToHalf())
                        manager.setPersonalOffset(next)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.personalOffsetSeconds <= -10.0)

                    Button {
                        manager.setPersonalOffset(0)
                    } label: {
                        Text(formattedOffset(manager.personalOffsetSeconds))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .frame(minWidth: 48)
                    }
                    .buttonStyle(.plain)

                    Button {
                        let next = min(10.0, (manager.personalOffsetSeconds + 0.5).roundedToHalf())
                        manager.setPersonalOffset(next)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.personalOffsetSeconds >= 10.0)
                }
            }

            HStack(spacing: 8) {
                Button {
                    manager.forceResync()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                        Text(L10n.t("watchparty.drawer.resync", "立即同步"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6.5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.12))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                if snapshot.canControlPlayback, let active = appState.activePlayback {
                    Button {
                        let descriptor = makeMediaDescriptor(item: active.item, server: active.server)
                        Task { await manager.bindCurrentMedia(descriptor) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "film")
                                .font(.system(size: 11, weight: .semibold))
                            Text(L10n.t("watchparty.drawer.bind_media", "绑定当前影片"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6.5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(appState.accentColor.opacity(0.55))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var statusColor: Color {
        switch manager.connectionState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected: return .gray
        }
    }

    private var localizedConnectionState: String {
        switch manager.connectionState {
        case .connected: return L10n.t("watchparty.state.connected", "已连接")
        case .connecting: return L10n.t("watchparty.state.connecting", "连接中")
        case .reconnecting: return L10n.t("watchparty.state.reconnecting", "重连中")
        case .disconnected: return L10n.t("watchparty.state.disconnected", "已断开")
        }
    }

    private func memberStatusText(_ member: WatchPartyMember) -> String {
        if !member.isConnected {
            return L10n.t("watchparty.drawer.member.offline", "离线")
        }
        if member.isBuffering {
            return L10n.t("watchparty.drawer.member.buffering", "缓冲中")
        }
        if abs(member.driftMs) >= 100 {
            return "\(member.driftMs > 0 ? "+" : "")\(member.driftMs)ms"
        }
        return L10n.t("watchparty.drawer.member.synced", "已同步")
    }

    private func formattedOffset(_ seconds: Double) -> String {
        if abs(seconds) < 0.05 { return "0.0s" }
        return String(format: "%+.1fs", seconds)
    }

    private func copyInvite(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copiedInviteRecently = true
        appState.showToast(
            L10n.f("watchparty.toast.code_copied", "已复制邀请码 %@", code),
            icon: "doc.on.doc.fill"
        )
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copiedInviteRecently = false
        }
    }

    private func makeMediaDescriptor(item: EmbyItem, server: EmbyServerConfig) -> WatchPartyMediaDescriptor {
        let filename = item.path.flatMap { URL(fileURLWithPath: $0).lastPathComponent }
        return WatchPartyMediaDescriptor(
            serverFingerprint: WatchPartyMediaDescriptor.normalizeServerFingerprint(server.activeBaseURL),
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
}

private extension Double {
    func roundedToHalf() -> Double {
        (self * 2.0).rounded() / 2.0
    }
}

/// Leaf view isolated so the 4Hz drift/RTT/clock-offset updates only redraw this single row,
/// never the rest of the drawer.
private struct WatchPartyDriftTelemetryRow: View {
    @ObservedObject var telemetryStore: WatchPartyTelemetryStore

    var body: some View {
        Text(L10n.f("watchparty.drawer.drift_label", "本地偏差 %@ ms", "\(telemetryStore.localDriftMs)"))
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.white.opacity(0.60))
    }
}
