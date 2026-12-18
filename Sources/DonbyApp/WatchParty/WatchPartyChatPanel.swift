import SwiftUI
import DonbyCore
import DonbyNetwork

public struct WatchPartyChatPanel: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject public var manager: WatchPartySessionManager
    @ObservedObject private var chatStore: WatchPartyChatStore
    @State private var draftMessage: String = ""

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    public init(manager: WatchPartySessionManager) {
        self.manager = manager
        self.chatStore = manager.chatStore
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("watchparty.chat.header", "房间聊天"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Spacer()
                if !chatStore.messages.isEmpty {
                    Text("\(chatStore.messages.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }
            }

            if chatStore.messages.isEmpty {
                Text(L10n.t("watchparty.chat.empty", "暂无消息，发条消息打个招呼吧"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.50))
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .center)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(chatStore.messages) { msg in
                                messageRow(msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(minHeight: 110, maxHeight: 190)
                    .onChange(of: chatStore.messages.count) { _ in
                        if let lastId = chatStore.messages.last?.id {
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(L10n.t("watchparty.chat.placeholder", "输入消息…"), text: $draftMessage)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
                    )
                    .onSubmit { sendDraft() }

                Button {
                    sendDraft()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(
                            Circle().fill(
                                canSend ? Color.white.opacity(0.22) : Color.white.opacity(0.08)
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help(L10n.t("watchparty.chat.send", "发送"))
            }
        }
        .onAppear {
            manager.setChatFocused(true)
        }
        .onDisappear {
            manager.setChatFocused(false)
        }
    }

    private var canSend: Bool {
        !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && manager.isInRoom
    }

    private func sendDraft() {
        let text = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, manager.isInRoom else { return }
        draftMessage = ""
        Task {
            await manager.sendChat(text)
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: WatchPartyChatMessage) -> some View {
        let isLocal = (msg.senderId == manager.activeSnapshot?.localMemberId)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(msg.senderName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isLocal ? appState.accentColor : Color.white.opacity(0.86))
                    .lineLimit(1)
                Spacer()
                Text(formattedTime(msg.timestampMs))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Text(msg.text)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isLocal ? Color.white.opacity(0.10) : Color.white.opacity(0.05))
        )
    }

    private func formattedTime(_ timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        return Self.timeFormatter.string(from: date)
    }
}
