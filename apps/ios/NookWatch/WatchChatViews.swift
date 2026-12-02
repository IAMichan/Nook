import SwiftUI

/// Your conversations with Nook, the newest first, and a new one by voice.
struct WatchConversationsView: View {
    @Binding var path: [WatchRoute]
    @EnvironmentObject private var client: WatchClient

    var body: some View {
        List {
            WatchDictateButton(title: String(localized: "Ask Nook"), systemImage: "waveform") { text in
                if let id = await client.askNook(text, in: nil) { path.append(.conversation(id)) }
            }
            ForEach(client.conversations.filter { $0.archived != true }) { chat in
                NavigationLink(value: WatchRoute.conversation(chat.id)) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        Text(chat.title)
                            .font(Theme.TextStyle.strong)
                            .lineLimit(2)
                        Text(chat.busy ? String(localized: "Writing…") : chat.preview)
                            .font(Theme.TextStyle.detail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .navigationTitle("Nook")
        .task { await client.loadChats() }
    }
}

/// One conversation with Nook: its messages, the newest at the bottom, and your next question by voice.
struct WatchConversationView: View {
    /// The last row, where the screen opens.
    private static let end = "end"
    let conversationID: String
    @EnvironmentObject private var client: WatchClient

    private var lines: [ChatLine] { client.chatLines[conversationID] ?? [] }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(lines) { line in
                    WatchBubble(text: line.text.isEmpty ? line.status : line.text, mine: !line.fromNook,
                                quiet: line.text.isEmpty, failed: line.failed)
                        .id(line.id)
                    if line.onMac {
                        Text("Open it on your Mac.")
                            .font(Theme.TextStyle.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .listRowBackground(Color.clear)
                    }
                }
                WatchDictateButton(title: String(localized: "Reply"), systemImage: "mic.fill") { text in
                    _ = await client.askNook(text, in: conversationID)
                }
                .id(Self.end)
            }
            .onChange(of: lines.last?.id) { _, last in
                if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
            // Opens at the newest message, once the rows are laid out (a watch list has no bottom anchor of its own).
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                proxy.scrollTo(Self.end, anchor: .bottom)
            }
        }
        .navigationTitle(client.conversations.first { $0.id == conversationID }?.title ?? "Nook")
        .task(id: conversationID) {
            // Again every few seconds while Nook writes, then once more for the finished answer; for two minutes at most.
            await client.loadChat(conversationID)
            var rounds = 0
            while !Task.isCancelled, rounds < 60, lines.contains(where: \.streaming) || lines.last?.fromNook == false {
                rounds += 1
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                await client.loadChat(conversationID)
            }
        }
    }
}

/// Every chat app in one inbox, as the Chats tab on the Mac shows it.
struct WatchInboxView: View {
    @EnvironmentObject private var client: WatchClient

    var body: some View {
        List {
            if client.inbox.isEmpty {
                Text("No chats yet.")
                    .font(Theme.TextStyle.detail)
                    .foregroundStyle(Theme.textTertiary)
            }
            ForEach(client.inbox) { chat in
                NavigationLink(value: WatchRoute.chat(chat.id)) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        HStack(spacing: Theme.Spacing.xs) {
                            Text(chat.name)
                                .font(Theme.TextStyle.strong)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if chat.unread > 0 {
                                Text(chat.unread, format: .number)
                                    .font(Theme.TextStyle.caption)
                                    .padding(.horizontal, Theme.Spacing.sm)
                                    .background(Theme.amber, in: Capsule())
                                    .foregroundStyle(Theme.ink)
                            }
                        }
                        Text(chat.appName)
                            .font(Theme.TextStyle.caption)
                            .foregroundStyle(Theme.textTertiary)
                        Text(chat.preview)
                            .font(Theme.TextStyle.detail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .navigationTitle("Chats")
        .task { await client.loadInbox() }
    }
}

/// One chat: the recent messages and, where its app takes them, your answer by voice.
struct WatchInboxChatView: View {
    /// The last row, where the screen opens.
    private static let end = "end"
    let chatID: String
    @EnvironmentObject private var client: WatchClient

    private var chat: InboxChatDigest? { client.inbox.first { $0.id == chatID } }
    private var lines: [InboxLine] { client.inboxLines[chatID] ?? [] }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(lines) { line in
                    VStack(alignment: line.fromMe ? .trailing : .leading, spacing: Theme.Spacing.xxs) {
                        if !line.sender.isEmpty, !line.fromMe {
                            Text(line.sender)
                                .font(Theme.TextStyle.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                        WatchBubble(text: line.text.isEmpty ? (line.attachment ?? "") : line.text, mine: line.fromMe,
                                    quiet: line.notice == true || line.deleted == true, failed: false)
                    }
                    .frame(maxWidth: .infinity, alignment: line.fromMe ? .trailing : .leading)
                    .listRowBackground(Color.clear)
                    .id(line.id)
                }
                Group {
                    if chat?.canSend == true {
                        WatchDictateButton(title: String(localized: "Reply"), systemImage: "mic.fill") { text in
                            await client.sendInbox(text, to: chatID)
                        }
                    } else {
                        Text("Nook can only read this chat: answer it in its own app.")
                            .font(Theme.TextStyle.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .listRowBackground(Color.clear)
                    }
                }
                .id(Self.end)
            }
            .onChange(of: lines.last?.id) { _, last in
                if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
            // Opens at the newest message, once the rows are laid out (a watch list has no bottom anchor of its own).
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                proxy.scrollTo(Self.end, anchor: .bottom)
            }
        }
        .navigationTitle(chat?.name ?? "")
        .task(id: chatID) {
            await client.loadInboxChat(chatID)
            if (chat?.unread ?? 0) > 0 { await client.markRead(chatID) }
        }
    }
}

/// A message as a bubble: yours on the right in your color, theirs on the left; a status or notice as a quiet line.
struct WatchBubble: View {
    let text: String
    let mine: Bool
    var quiet = false
    var failed = false

    var body: some View {
        if quiet {
            Text(text)
                .font(Theme.TextStyle.caption)
                .foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowBackground(Color.clear)
        } else {
            Text(text)
                .font(Theme.TextStyle.detail)
                .foregroundStyle(failed ? Theme.coral : Theme.paper)
                .padding(Theme.Spacing.sm)
                .background(mine ? Theme.chatMine : Theme.chatTheirs, in: RoundedRectangle(cornerRadius: Theme.Radius.chatBubble))
                .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
                .listRowBackground(Color.clear)
        }
    }
}
