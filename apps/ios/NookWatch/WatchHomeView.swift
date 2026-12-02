import SwiftUI

/// The watch's one list: talk to Nook, then every session with what needs you on top, then your conversations and chats.
struct WatchHomeView: View {
    @EnvironmentObject private var client: WatchClient
    @State private var path: [WatchRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !client.paired {
                    Text("Pair Nook Companion on your iPhone with your computer first.")
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(Theme.textSecondary)
                }
                Section {
                    WatchDictateButton(title: String(localized: "Ask Nook"), systemImage: "waveform") { text in
                        if let id = await client.askNook(text, in: nil) { path.append(.conversation(id)) }
                    }
                }
                Section {
                    if client.ordered.isEmpty {
                        Text("Nothing needs you.")
                            .font(Theme.TextStyle.detail)
                            .foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(client.ordered) { session in
                        NavigationLink(value: WatchRoute.session(session.id)) { WatchSessionRow(session: session) }
                    }
                } header: {
                    Text("Agents")
                } footer: {
                    WatchStatusLine()
                }
                Section {
                    NavigationLink(value: WatchRoute.conversations) {
                        Label("Conversations", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    NavigationLink(value: WatchRoute.inbox) {
                        Label("Chats", systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
            .navigationTitle("Nook")
            .navigationDestination(for: WatchRoute.self) { route in
                switch route {
                case .session(let id): WatchSessionView(sessionID: id)
                case .conversations: WatchConversationsView(path: $path)
                case .conversation(let id): WatchConversationView(conversationID: id)
                case .inbox: WatchInboxView()
                case .chat(let id): WatchInboxChatView(chatID: id)
                }
            }
            .refreshable { await client.refresh() }
            .task { await client.refresh() }
        }
        .watchNotice()
        #if DEBUG
        .onAppear { if path.isEmpty, let route = WatchClient.demoRoute { path = [route] } }
        #endif
    }
}

/// A session in the list: its state as a mark and a word, its title, and what waits on you.
struct WatchSessionRow: View {
    let session: SessionDigest

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: Theme.symbol(session.attention))
                    .foregroundStyle(Theme.color(session.attention))
                Text(Theme.shortWord(session.attention))
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(Theme.color(session.attention))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 0)
                Text(session.agent)
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            Text(session.title)
                .font(Theme.TextStyle.strong)
                .lineLimit(2)
            if let item = session.items.first {
                Text(item.title)
                    .font(Theme.TextStyle.detail)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, Theme.Spacing.xxs)
    }
}

/// Which computer the list is from, and how fresh it is.
struct WatchStatusLine: View {
    @EnvironmentObject private var client: WatchClient

    var body: some View {
        if let snapshot = client.snapshot, snapshot.paired {
            let time = Date(timeIntervalSince1970: snapshot.updated).formatted(date: .omitted, time: .shortened)
            Text(snapshot.connected ? "\(snapshot.macName) · \(time)" : String(localized: "Last updated \(time) · not connected"))
                .font(Theme.TextStyle.caption)
                .foregroundStyle(Theme.textTertiary)
        } else if !client.reachable {
            Text("Your iPhone can't be reached.")
                .font(Theme.TextStyle.caption)
                .foregroundStyle(Theme.textTertiary)
        }
    }
}

/// A button that asks for words (dictation first, as the watch offers it) and hands them on; nothing goes out empty.
struct WatchDictateButton: View {
    let title: String
    let systemImage: String
    var prompt: String? = nil
    let action: (String) async -> Void
    @State private var sending = false

    var body: some View {
        TextFieldLink(prompt: Text(prompt ?? title)) {
            Label(title, systemImage: sending ? "ellipsis" : systemImage)
        } onSubmit: { text in
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return }
            sending = true
            Task {
                await action(words)
                sending = false
            }
        }
        .disabled(sending)
    }
}

extension View {
    /// The client's notice as a short line over the screen, gone after a few seconds.
    func watchNotice() -> some View { modifier(WatchNotice()) }
}

private struct WatchNotice: ViewModifier {
    @EnvironmentObject private var client: WatchClient

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let notice = client.notice {
                Text(notice)
                    .font(Theme.TextStyle.detail)
                    .multilineTextAlignment(.center)
                    .padding(Theme.Spacing.md)
                    .background(Theme.smoke, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .padding(.horizontal, Theme.Spacing.xs)
                    .transition(.opacity)
                    .onTapGesture { client.notice = nil }
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(4))
                        if client.notice == notice { client.notice = nil }
                    }
            }
        }
        .nookAnimation(value: client.notice)
    }
}
