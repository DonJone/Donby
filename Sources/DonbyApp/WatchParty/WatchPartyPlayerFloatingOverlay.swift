import SwiftUI
import DonbyCore
import DonbyNetwork

/// Lightweight, non-blocking overlay mounted on top of `PlayerView` for Watch Party chat toasts,
/// buffering barrier notices, and generic info toasts. Built on a `Color.clear` base with
/// `.allowsHitTesting(false)` plus sibling `.overlay(...)` content views, since a parent's
/// `.allowsHitTesting(false)` disables hit-testing for its ENTIRE subtree and a child's
/// `.allowsHitTesting(true)` cannot override that -- empty space must never be a descendant of
/// a hit-testing-disabled container if it needs to stay tappable. Leaf rows observe the narrow
/// `WatchPartySessionManager.shared.overlayStore` surface (not the whole manager) so they only
/// republish on real overlay-relevant changes, avoiding redraw storms.
public struct WatchPartyPlayerFloatingOverlay: View {
    public let onOpenDrawer: () -> Void
    public let isControlsVisible: Bool

    public init(onOpenDrawer: @escaping () -> Void, isControlsVisible: Bool = false) {
        self.onOpenDrawer = onOpenDrawer
        self.isControlsVisible = isControlsVisible
    }

    public var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .top) {
                WatchPartyInfoToastRow()
                    .padding(.top, isControlsVisible ? 64 : 16)
            }
            .overlay(alignment: .top) {
                WatchPartyBufferingBarrierRow()
                    .padding(.top, isControlsVisible ? 102 : 54)
            }
            .overlay(alignment: .bottomLeading) {
                WatchPartyChatToastRow(onTap: onOpenDrawer)
                    .padding(.leading, 16)
                    .padding(.bottom, isControlsVisible ? 108 : 24)
            }
            .animation(.easeInOut(duration: 0.2), value: isControlsVisible)
    }
}

private struct WatchPartyChatToastRow: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var chatStore = WatchPartySessionManager.shared.chatStore
    let onTap: () -> Void

    var body: some View {
        if let toast = chatStore.latestToastMessage {
            Button(action: onTap) {
                HStack(alignment: .top, spacing: 6) {
                    Text(toast.senderName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(appState.accentColor)
                        .lineLimit(1)
                    Text(toast.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: 340, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.62))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .move(edge: .leading)))
            .animation(.easeOut(duration: 0.22), value: chatStore.latestToastMessage?.id)
        }
    }
}

private struct WatchPartyBufferingBarrierRow: View {
    @ObservedObject private var overlayStore = WatchPartySessionManager.shared.overlayStore

    var body: some View {
        if overlayStore.isBufferingBarrierActive {
            HStack(spacing: 8) {
                Image(systemName: "hourglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text(String(format: L10n.t("watchparty.buffering.waiting_for", "等待 %@ 缓冲中…"), overlayStore.bufferingMemberNames.joined(separator: ", ")))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                if overlayStore.canForceResumeBuffering {
                    Button {
                        WatchPartySessionManager.shared.resumeAnyway()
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
    @ObservedObject private var overlayStore = WatchPartySessionManager.shared.overlayStore

    var body: some View {
        if let toast = overlayStore.activeToastText, !toast.isEmpty {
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
