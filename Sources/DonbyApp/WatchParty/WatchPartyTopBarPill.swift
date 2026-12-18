import SwiftUI
import DonbyCore
import DonbyNetwork

public struct WatchPartyTopBarPill: View {
    @ObservedObject public var manager: WatchPartySessionManager
    public let isDrawerActive: Bool
    public let onTap: () -> Void

    public init(
        manager: WatchPartySessionManager,
        isDrawerActive: Bool,
        onTap: @escaping () -> Void
    ) {
        self.manager = manager
        self.isDrawerActive = isDrawerActive
        self.onTap = onTap
    }

    public var body: some View {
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

                if manager.unreadChatCount > 0 && !isDrawerActive {
                    Text("\(min(manager.unreadChatCount, 99))")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.accentColor))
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
