import SwiftUI
import DonbyCore
import DonbyNetwork

/// Lightweight, non-blocking overlay mounted on top of `PlayerView` for Watch Party chat toasts,
/// buffering barrier notices, and generic info toasts. Deliberately never observes
/// `WatchPartySessionManager.shared.telemetryStore` (4Hz drift updates) to avoid redraw storms.
public struct WatchPartyPlayerFloatingOverlay: View {
    public let onOpenDrawer: () -> Void

    public init(onOpenDrawer: @escaping () -> Void) {
        self.onOpenDrawer = onOpenDrawer
    }

    public var body: some View {
        ZStack {
            VStack {
                WatchPartyInfoToastRow()
                Spacer()
            }
            .padding(.top, 14)

            VStack {
                Spacer()
                HStack {
                    WatchPartyChatToastRow(onTap: onOpenDrawer)
                    Spacer()
                }
                .padding(.leading, 16)
                .padding(.bottom, 16)
            }

            VStack {
                WatchPartyBufferingBarrierRow()
                Spacer()
            }
            .padding(.top, 54)
        }
        .allowsHitTesting(true)
    }
}

private struct WatchPartyChatToastRow: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var chatStore = WatchPartySessionManager.shared.chatStore
    let onTap: () -> Void

    var body: some View {
        if let toast = chatStore.latestToastMessage {
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Text(toast.senderName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(appState.accentColor)
                        .lineLimit(1)
                    Text(toast.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(Color.black.opacity(0.62))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .move(edge: .leading)))
            .animation(.easeOut(duration: 0.22), value: chatStore.latestToastMessage?.id)
        }
    }
}

private struct WatchPartyBufferingBarrierRow: View {
    @ObservedObject private var manager = WatchPartySessionManager.shared

    private var isBarrierActive: Bool {
        guard manager.isInRoom, !manager.bufferingMemberNames.isEmpty else { return false }
        let playback = manager.activeSnapshot?.playbackState
        return playback == .buffering || playback == .paused
    }

    var body: some View {
        if isBarrierActive {
            HStack(spacing: 8) {
                Image(systemName: "hourglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text(String(format: L10n.t("watchparty.buffering.waiting_for", "等待 %@ 缓冲中…"), manager.bufferingMemberNames.joined(separator: ", ")))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                if manager.activeSnapshot?.isHost == true {
                    Button {
                        manager.resumeAnyway()
                    } label: {
                        Text(L10n.t("watchparty.buffering.resume_anyway", "仍要继续"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(Color.black.opacity(0.58))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
            )
        }
    }
}

private struct WatchPartyInfoToastRow: View {
    @ObservedObject private var manager = WatchPartySessionManager.shared

    var body: some View {
        if let toast = manager.activeToastText, !toast.isEmpty {
            Text(toast)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(Color.black.opacity(0.55))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
                )
                .transition(.opacity)
                .animation(.easeOut(duration: 0.2), value: toast)
        }
    }
}
