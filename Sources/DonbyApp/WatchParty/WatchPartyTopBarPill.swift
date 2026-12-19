import SwiftUI
import DonbyCore
import DonbyNetwork

public struct WatchPartyTopBarPill: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject public var manager: WatchPartySessionManager
    @ObservedObject private var chatStore: WatchPartyChatStore
    public let isDrawerActive: Bool
    public let onTap: () -> Void

    private let item: EmbyItem?
    private let server: EmbyServerConfig?
    private let localURL: URL?

    public init(
        manager: WatchPartySessionManager,
        isDrawerActive: Bool,
        item: EmbyItem? = nil,
        server: EmbyServerConfig? = nil,
        localURL: URL? = nil,
        onTap: @escaping () -> Void
    ) {
        self.manager = manager
        self.chatStore = manager.chatStore
        self.isDrawerActive = isDrawerActive
        self.item = item
        self.server = server
        self.localURL = localURL
        self.onTap = onTap
    }

    public var body: some View {
        Group {
            if manager.isInRoom {
                inRoomPill
            } else {
                notInRoomPill
            }
        }
    }

    private var notInRoomPill: some View {
        Button {
            manager.bindAppState(appState)
            manager.openLobby(tab: .create, item: item, server: server, localURL: localURL, host: .playerWindow)
        } label: {
            Image(systemName: "person.2")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 26, height: 26)
                .background(
                    Circle().fill(Color.black.opacity(0.42))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("watchparty.entry.start_from_player", "发起观影房"))
    }

    private var inRoomPill: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6.5, height: 6.5)

                Text(L10n.f(
                    "watchparty.pill.badge",
                    "观影房 %lld",
                    Int(manager.activeSnapshot?.members.count ?? 1)
                ))
                .font(.system(size: 11.5, weight: .semibold))

                if let code = manager.activeSnapshot?.roomCode, !code.isEmpty {
                    Text(code)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .opacity(0.85)
                }

                if chatStore.unreadCount > 0 && !isDrawerActive {
                    Text("\(min(chatStore.unreadCount, 99))")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(appState.accentColor))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(isDrawerActive ? Color.white.opacity(0.22) : Color.black.opacity(0.55))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isDrawerActive ? Color.white.opacity(0.42) : Color.white.opacity(0.20),
                                lineWidth: isDrawerActive ? 0.9 : 0.6
                            )
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(L10n.t("watchparty.pill.tooltip", "打开观影房面板"))
    }

    private var statusColor: Color {
        switch manager.connectionState {
        case .connected:
            return .green
        case .connecting, .reconnecting:
            return .orange
        case .disconnected:
            return .gray
        }
    }
}
