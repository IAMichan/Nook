import SwiftUI
import UIKit

/// Where the Chat tab navigates: a chat that exists, or a new one with an optional first question (the id only makes
/// each "new chat" its own screen), and the archive of conversations (`CompanionFeature.nookChats`).
enum ChatRoute: Hashable {
    case new(UUID, String)
    case open(String)
    case archive
    /// The Mac's scheduled tasks (`ScheduledTasksView`).
    case scheduled
    /// A session opened from the Nook tab (For you, a scheduled task's run): pushed there, so Back returns to the Nook
    /// tab instead of leaving you on Agents.
    case session(String)
    /// A chat in your apps opened from the Nook tab's For you, pushed there for the same reason.
    case inboxChat(String)
}

/// The screen a chat route opens: pushed on the phone, beside the list on the iPad (`CompanionSplitView`).
struct ChatDestination: View {
    let route: ChatRoute

    var body: some View {
        switch route {
        case .new(_, let prompt): ChatView(conversationID: nil, prompt: prompt)
        case .open(let id): ChatView(conversationID: id)
        case .archive: NookArchiveView()
        case .scheduled: ScheduledTasksView()
        case .session(let id): SessionDetailView(sessionID: id)
        case .inboxChat(let id): InboxChatView(chatID: id)
        }
    }
}

/// A few first questions, so an empty chat is never a blank page: the Mac's own starters (`HomeDigest.suggestions`),
/// built from your day, or these from a Mac that does not send them.
enum ChatSuggestions {
    static var all: [String] {
        [String(localized: "What’s on my calendar today?"),
         String(localized: "Summarize my unread mail."),
         String(localized: "What did my agents do today?")]
    }

    static func starters(_ home: HomeDigest?) -> [String] {
        guard let suggestions = home?.suggestions, !suggestions.isEmpty else { return all }
        return Array(suggestions.prefix(4))
    }
}

// MARK: The list

/// The Nook tab, as on the Mac: the home (the greeting, For you, At a glance, Start with) with the box to ask Nook
/// something at the bottom, and his conversations (the same as in the notch) under it, as the Mac's list orders them:
/// what asks for you on top, the pinned ones, then by age, with a search and the archive. Asking starts a new chat.
struct ChatListView: View {
    @EnvironmentObject private var client: CompanionClient
    @Binding var path: [ChatRoute]
    @State private var text = ""
    @State private var query = ""
    @State private var menu = NookChatMenuState()
    /// The box is in use: only then do the model, access and sources show under it, so the home stays calm.
    @FocusState private var composing: Bool
    /// Keeps the tab from asking the Mac again each time it comes back on screen (a tab switch, Back from a chat).
    @State private var pacer = LoadPacer()

    private var listsLikeTheMac: Bool { client.can(CompanionFeature.nookChats) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                PanelHeader()
                VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                    ConnectionLine()
                    // What needs you across agents and chats, at a glance; an empty first visit leaves the stage to Nook.
                    if showsOverview { AttentionOverview() }
                    if let home = client.home, client.allows(.read) {
                        HomeGlanceRow(home: home, ask: ask)
                    }
                    if !client.can(CompanionFeature.chat) {
                        WSEmptyState(symbol: "arrow.down.circle", title: String(localized: "Update Nook on your Mac"),
                                   message: String(localized: "Update Nook on your Mac to chat with Nook from your phone."))
                    } else {
                        if !client.brainReady {
                            Banner(text: String(localized: "Nook has no brain set up on your Mac yet: choose one in Nook › Settings."), symbol: "brain")
                        }
                        // New chats whose first question waits for the Mac.
                        ForEach(client.outbox.questions(in: nil)) { entry in
                            WaitingRow(symbol: "sparkles", title: entry.request.text ?? "",
                                       detail: String(localized: "New chat · waiting for your Mac")) { client.discardWaiting(entry.id) }
                        }
                        // Nook's starters show with him on a first visit; later they wait above the box until you
                        // tap into it, so the home stays calm.
                        if client.conversations.isEmpty {
                            AskNook(suggestions: ChatSuggestions.starters(client.home)) { ask($0) }
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.xl)
                if !client.conversations.isEmpty || client.nookArchived > 0 {
                    if listsLikeTheMac {
                        NookConversationList(query: $query, menu: $menu)
                    } else {
                        SectionHeader(title: String(localized: "Recent"))
                            .padding(.horizontal, Theme.Spacing.xl)
                            .padding(.bottom, Theme.Spacing.xs)
                        VStack(spacing: Theme.Spacing.xxs) {
                            ForEach(client.conversations) { conversation in
                                OpenLink(value: ChatRoute.open(conversation.id)) { ChatRow(conversation: conversation) }
                                    .buttonStyle(RowPress())
                            }
                        }
                        .padding(.horizontal, Theme.Spacing.md)
                    }
                }
                // What Nook and the agents do by themselves at set times: one quiet row at the foot, beside the archive.
                if client.showsScheduledTasks {
                    ScheduledTasksRow()
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.top, client.nookArchived > 0 ? 0 : Theme.Spacing.lg)
                }
            }
            .padding(.bottom, Theme.Spacing.xxl)
            .animation(Theme.reveal, value: client.conversations)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollsToTopOnReselect(.nook)
        .safeAreaInset(edge: .bottom) {
            if client.can(CompanionFeature.chat) {
                ComposerDock {
                    // The starters, once there are conversations: a quiet row above the box while you are in it.
                    if composing, text.isEmpty, !client.conversations.isEmpty {
                        StarterStrip(suggestions: ChatSuggestions.starters(client.home)) { suggestion in
                            composing = false
                            ask(suggestion)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    let submit = {
                        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        text = ""
                        ask(question)
                    }
                    // With a Mac that offers them, the model, access and sources under the box, as on the Mac's home.
                    if client.can(CompanionFeature.nookComposer) {
                        SessionComposer(text: $text, prompt: "Ask Nook", canSend: client.brainReady, focus: $composing,
                                        showsControls: composing || !text.isEmpty, onSend: submit) {
                            NookComposerChoices(conversation: nil)
                        }
                        .keepsDraft($text, for: .newNookChat)
                    } else {
                        SessionComposer(text: $text, prompt: "Ask Nook", canSend: client.brainReady, focus: $composing,
                                        onSend: submit)
                            .keepsDraft($text, for: .newNookChat)
                    }
                }
                .animation(Theme.reveal, value: composing || !text.isEmpty)
            }
        }
        .nookChatMenu($menu)
        .task {
            await pacer.run("composer", every: .seconds(60), fresh: client.nookComposer != nil) {
                await client.loadNookComposer(conversation: nil)
            }
        }
        .refreshable {
            await client.loadChats()
            await client.loadHome()
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(for: ChatRoute.self) { route in ChatDestination(route: route) }
        .screen()
        // Each look waits for its interval since the last one (`LoadPacer`), also across a tab switch or Back from a
        // chat, so coming back shows what is kept at once instead of asking the Mac for all of it again.
        .task {
            // A Mac that sends Nook's conversations by itself (`liveChats`) needs one look now and then; otherwise every
            // few seconds.
            while !Task.isCancelled {
                await pacer.run("chats", every: client.chatsAreLive ? .seconds(60) : .seconds(5)) { await client.loadChats() }
                repeat { try? await Task.sleep(for: .seconds(5)) } while !Task.isCancelled && client.chatsAreLive
            }
        }
        .task {
            // The home changes slowly (the next meeting, the limits, what plays): a look every minute while it shows.
            await pacer.loop("home", every: .seconds(60), fresh: client.home != nil) { await client.loadHome() }
        }
        .task {
            // Scheduled tasks change slower still: a look every few minutes while the tab shows.
            await pacer.loop("tasks", every: .seconds(180), fresh: client.scheduledTasks != nil) { await client.loadScheduledTasks() }
        }
    }

    /// The overview shows once there is something to tell: sessions, chats, the Mac's home, or earlier conversations.
    private var showsOverview: Bool {
        !client.sessions.isEmpty || !client.conversations.isEmpty || (client.allows(.chats) && !client.inbox.isEmpty)
            || client.home != nil
    }

    /// A new chat that opens with this question.
    private func ask(_ question: String) {
        guard !question.isEmpty else { return }
        path.append(.new(UUID(), question))
    }
}

/// Nook's conversations in the Mac's order (`NookList`): what asks something of you on a card of its own, then the
/// pinned ones and the rest by age, as one list under one header (each row says when), the most recent few first with
/// the rest a tap away, and the archive at the foot. A long press on a row offers what its menu on the Mac does.
private struct NookConversationList: View {
    @EnvironmentObject private var client: CompanionClient
    @Binding var query: String
    @Binding var menu: NookChatMenuState
    @State private var showsAll = false

    /// The rows the list shows before "Show all".
    private static let shortList = 6

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        // The Mac sends its whole open list, so a search there finds what a search here finds: the same words matched.
        let shown = client.conversations.filter { NookChatSections.matches($0, query: query) }
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let sections = NookChatSections.sections(shown, searching: searching, now: context.date)
            let rest = sections.groups.flatMap(\.chats)
            let cut = searching || showsAll ? rest.count : Self.shortList
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                SectionHeader(title: String(localized: "Conversations"))
                    .padding(.horizontal, Theme.Spacing.xl)
                    .padding(.top, Theme.Spacing.xl)
                if client.conversations.count > Self.shortList || searching {
                    NookSearchField(prompt: "Search conversations", text: $query)
                        .padding(.horizontal, Theme.Spacing.xl)
                        .padding(.bottom, Theme.Spacing.sm)
                }
                if searching, shown.isEmpty {
                    ListEmptyNote(String(localized: "No matches"))
                        .padding(.horizontal, Theme.Spacing.xl)
                        .padding(.vertical, Theme.Spacing.md)
                }
                if !sections.attention.isEmpty {
                    // What asks something of you, on a card on top, so it never hides between the read ones.
                    rows(sections.attention)
                        .padding(.vertical, Theme.Spacing.xs)
                        .cardBackground(Theme.surface, stroke: Theme.line2, radius: Theme.Radius.panel)
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.bottom, Theme.Spacing.sm)
                }
                rows(Array(rest.prefix(cut)))
                    .padding(.horizontal, Theme.Spacing.md)
                if rest.count > cut {
                    Button {
                        Haptics.tap()
                        withAnimation(Theme.reveal) { showsAll = true }
                    } label: {
                        footRow(symbol: "chevron.down", title: String(localized: "Show all"), count: rest.count)
                    }
                    .buttonStyle(RowPress())
                    .padding(.horizontal, Theme.Spacing.md)
                }
                if client.nookArchived > 0 {
                    OpenLink(value: ChatRoute.archive) {
                        footRow(symbol: "archivebox", title: String(localized: "Archived"), count: client.nookArchived,
                                chevron: "chevron.right")
                    }
                    .buttonStyle(RowPress())
                    .padding(.horizontal, Theme.Spacing.md)
                    .padding(.top, Theme.Spacing.lg)
                }
            }
        }
    }

    /// A quiet row at the list's foot ("Show all", "Archived"), as the Scheduled row under it.
    private func footRow(symbol: String, title: String, count: Int, chevron: String? = nil) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(icon: symbol).font(Theme.font(13, .medium)).foregroundStyle(Theme.textSecondary)
            Text(verbatim: title).font(Theme.TextStyle.strong).foregroundStyle(Theme.textStrong)
            Text(count, format: .number)
                .font(Theme.TextStyle.caption).monospacedDigit().foregroundStyle(Theme.textTertiary)
            Spacer()
            if let chevron {
                Image(icon: chevron).font(Theme.font(11, .semibold)).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func rows(_ chats: [ChatDigest]) -> some View {
        VStack(spacing: Theme.Spacing.xxs) {
            ForEach(chats) { conversation in
                OpenLink(value: ChatRoute.open(conversation.id)) { ChatRow(conversation: conversation) }
                    .buttonStyle(RowPress())
                    .contextMenu { NookChatMenuItems(chat: conversation, menu: $menu) }
            }
        }
    }
}

/// The archived conversations, as the Mac's archive shelf: searchable, each with its menu (Unarchive, Delete…).
struct NookArchiveView: View {
    @EnvironmentObject private var client: CompanionClient
    @State private var query = ""
    @State private var menu = NookChatMenuState()

    private var found: [ChatDigest] { client.nookFound ?? [] }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                NookSearchField(prompt: "Search the archive", text: $query)
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.bottom, Theme.Spacing.md)
                if client.nookFound != nil, found.isEmpty {
                    ListEmptyNote(query.isEmpty ? String(localized: "The archive is empty") : String(localized: "No matches"))
                        .padding(.horizontal, Theme.Spacing.xl)
                }
                ForEach(found) { conversation in
                    OpenLink(value: ChatRoute.open(conversation.id)) { ChatRow(conversation: conversation) }
                        .buttonStyle(RowPress())
                        .contextMenu { NookChatMenuItems(chat: conversation, menu: $menu) }
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.lg)
            .readingColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { SheetTitle(title: String(localized: "Archived"), subtitle: "Nook") } }
        .nookChatMenu($menu)
        .screen()
        .refreshable { await client.searchNookChats(query, archive: true) }
        .task(id: query) {
            // A pause after the last key, so a search goes once per word instead of once per letter.
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            await client.searchNookChats(query, archive: true)
        }
        // The list changed (something archived or brought back): the archive is read again.
        .onChange(of: client.nookArchived) { _, _ in Task { await client.searchNookChats(query, archive: true) } }
        .onDisappear { client.nookFound = nil }
    }
}

/// A conversation with Nook, as a row of the Mac's list: its title with when on the right, and how it ended under it;
/// a dot while an answer waits unread, a pin when it is pinned, and the questions that wait in line.
struct ChatRow: View {
    let conversation: ChatDigest

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                if conversation.unread == true, !conversation.busy, !conversation.waiting {
                    Circle().fill(Theme.iris).frame(width: 7, height: 7)
                        .accessibilityLabel("Unread")
                }
                Text(conversation.title).font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                if conversation.pinned == true {
                    Image(icon: "pin.fill").font(Theme.font(9)).foregroundStyle(Theme.textTertiary)
                        .accessibilityLabel("Pinned")
                }
                Spacer(minLength: Theme.Spacing.md)
                if conversation.waiting {
                    StatusPill(attention: "input", short: true)
                } else {
                    Text(Date(timeIntervalSince1970: conversation.updated), format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
            if conversation.busy {
                HStack(spacing: Theme.Spacing.sm) {
                    PulseDot(color: Theme.blue, size: 6)
                    Text("Writing…")
                    if let queued = conversation.queued?.count, queued > 0 {
                        Text(verbatim: "·")
                        Text("\(queued) waiting")
                    }
                }
                .font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary)
            } else if !conversation.preview.isEmpty {
                Text(conversation.preview).font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md + Theme.Spacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: The conversation menu

/// What a conversation's menu is busy with: the new name being typed, and the delete that waits for a yes.
struct NookChatMenuState {
    var renaming: ChatDigest?
    var name = ""
    var deleting: ChatDigest?
    /// Set when a delete went through, so an open conversation can close.
    var deleted: String?
}

/// The Mac's conversation menu (`NookTab.conversationMenu`, the list's right-click), for a long press on a row and the
/// "…" in a conversation's header: rename, pin, mark unread, copy, archive and delete; retry in the conversation.
struct NookChatMenuItems: View {
    @EnvironmentObject private var client: CompanionClient
    let chat: ChatDigest
    @Binding var menu: NookChatMenuState
    /// In the conversation itself: Nook answers the last question again.
    var offersRetry = false

    var body: some View {
        Button {
            menu.name = chat.title
            menu.renaming = chat
        } label: { Label("Rename", systemImage: "pencil") }
        if chat.archived != true {
            Button { act(.init(kind: .pin, value: chat.pinned != true)) } label: {
                Label(chat.pinned == true ? "Unpin" : "Pin", systemImage: chat.pinned == true ? "pin.slash" : "pin")
            }
        }
        if chat.unread == true {
            Button { act(.init(kind: .markUnread, value: false)) } label: { Label("Mark as read", systemImage: "envelope.open") }
        } else {
            Button { act(.init(kind: .markUnread, value: true)) } label: { Label("Mark as unread", systemImage: "envelope.badge") }
        }
        Button {
            Task {
                // The messages the phone has; a conversation not opened yet is read first.
                if client.chatLines[chat.id] == nil { await client.loadChat(chat.id) }
                UIPasteboard.general.string = client.nookMarkdown(chat.id)
                Haptics.success()
            }
        } label: { Label("Copy conversation", systemImage: "doc.on.doc") }
        if offersRetry {
            Button { act(.init(kind: .retry)) } label: { Label("Retry last answer", systemImage: "arrow.clockwise") }
                .disabled(chat.busy)
        }
        Divider()
        if chat.archived == true {
            Button { act(.init(kind: .archive, value: false)) } label: { Label("Unarchive", systemImage: "tray.and.arrow.up") }
                .disabled(chat.busy)
        } else {
            Button { act(.init(kind: .archive, value: true)) } label: { Label("Archive", systemImage: "archivebox") }
                .disabled(chat.busy)
        }
        Button(role: .destructive) { menu.deleting = chat } label: { Label("Delete", systemImage: "trash") }
            .disabled(chat.busy)
    }

    private func act(_ action: NookChatAction) {
        Haptics.tap()
        Task { await client.actOnNookChat(chat.id, action) }
    }
}

extension View {
    /// The new name and the question before a delete, for the conversation menu's `menu`.
    func nookChatMenu(_ menu: Binding<NookChatMenuState>) -> some View {
        modifier(NookChatMenuDialogs(menu: menu))
    }
}

private struct NookChatMenuDialogs: ViewModifier {
    @EnvironmentObject private var client: CompanionClient
    @Binding var menu: NookChatMenuState

    func body(content: Content) -> some View {
        content
            .alert("Rename conversation", isPresented: Binding(get: { menu.renaming != nil }, set: { if !$0 { menu.renaming = nil } }),
                   presenting: menu.renaming) { chat in
                TextField("Name", text: $menu.name)
                Button("Rename") {
                    let name = String(menu.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(NookChatAction.titleLimit))
                    guard !name.isEmpty, name != chat.title else { return }
                    Task { await client.actOnNookChat(chat.id, .init(kind: .rename, text: name)) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(menu.deleting.map { String(localized: "Delete “\($0.title)”?") } ?? "",
                                isPresented: Binding(get: { menu.deleting != nil }, set: { if !$0 { menu.deleting = nil } }),
                                titleVisibility: .visible, presenting: menu.deleting) { chat in
                Button("Delete", role: .destructive) {
                    Task {
                        if await client.actOnNookChat(chat.id, .init(kind: .delete)) {
                            Haptics.success()
                            menu.deleted = chat.id
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The conversation is gone from Nook on your Mac too. This cannot be undone.")
            }
    }
}

/// An empty chat, as the Mac's empty Nook tab: Nook, one line that says what he can do, and the starters two per row.
private struct AskNook: View {
    var suggestions = ChatSuggestions.all
    let pick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                NookMark(size: 44)
                    .background(NookAura(size: 150))
                    .padding(.bottom, Theme.Spacing.md)
                Text("Ask Nook anything").font(Theme.TextStyle.display).foregroundStyle(Theme.paper)
                Text("Your calendar, mail, notes, or the web. Plans and drafts wait for your approval on your Mac.")
                    .font(Theme.TextStyle.body).foregroundStyle(Theme.textSecondary)
            }
            SuggestionGrid(suggestions: suggestions, ask: pick)
        }
        .padding(.top, Theme.Spacing.xxl)
    }
}

// MARK: One chat

struct ChatView: View {
    @EnvironmentObject private var client: CompanionClient
    @State private var id: String?
    @State private var text = ""
    @State private var sending = false
    /// A suggestion picked on the list, sent once when the screen opens.
    private let prompt: String
    @State private var promptSent = false
    /// The question that started this chat waits in the outbox: its request id, until the Mac took it.
    @State private var waitingFor: String?
    /// This screen's own watch of the conversation (`CompanionClient.watchConversation`).
    @State private var watchOwner = UUID()
    /// Pictures that go with the next question (`CompanionFeature.nookChats`).
    @State private var images: [CompanionImage] = []
    @State private var menu = NookChatMenuState()
    /// The box is in use: only then do the model, access and sources show under it, so the conversation stays calm.
    @FocusState private var composing: Bool
    @Environment(\.dismiss) private var dismiss

    init(conversationID: String?, prompt: String = "") {
        _id = State(initialValue: conversationID)
        self.prompt = prompt
    }

    private var lines: [ChatLine] { id.flatMap { client.chatLines[$0] } ?? [] }
    private var busy: Bool { sending || lines.last?.streaming == true }
    /// Questions of this chat that wait in the outbox for the Mac: in it, or (a new chat) the one asked here.
    private var waiting: [CompanionOutbox.Entry] {
        guard let id else { return client.outbox.entries.filter { $0.id == waitingFor } }
        return client.outbox.questions(in: id)
    }
    /// Changes when something new comes in at the end: a line, Nook's answer streaming in, a question waiting.
    private var followKey: [String] {
        [lines.last?.id ?? "", String(lines.last?.text.count ?? 0), String(lines.count), String(waiting.count), sending ? "1" : "0"]
    }
    private var title: String {
        id.flatMap { client.nookDigest($0)?.title } ?? String(localized: "New chat")
    }
    private var digest: ChatDigest? { id.flatMap { client.nookDigest($0) } }
    /// The Mac does what its Nook tab does: questions wait in line while Nook answers, pictures go with them.
    private var likeTheMac: Bool { client.can(CompanionFeature.nookChats) }

    var body: some View {
        ConversationScroll(followKey: followKey) { _ in
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                if lines.isEmpty, !sending, waiting.isEmpty {
                    if id != nil, client.isOffline {
                        // An earlier chat the phone did not keep: it opens once the Mac answers.
                        OfflineNote(text: String(localized: "This chat is not kept on this iPhone yet. It opens once your Mac is connected."))
                            .appearsAfterDelay()
                    } else if let id, client.chatLines[id] == nil {
                        // An earlier chat whose messages are on their way: it loads, as a session does, instead of
                        // greeting you as an empty new chat.
                        TranscriptLoading()
                    } else {
                        AskNook { send($0) }
                    }
                }
                ForEach(lines) { ChatLineView(line: $0, conversation: id) }
                if sending, lines.last?.fromNook != true { ThinkingLine(status: "") }
                // What waits for the Mac, dimmed, until it takes it.
                ForEach(waiting) { entry in
                    TranscriptUserMessage(text: entry.request.text ?? "", pending: true)
                }
            }
            .padding(.horizontal, CompanionLayout.conversationMargin)
            .padding(.vertical, Theme.Spacing.lg)
            .readingColumn()
        } floating: {
            EmptyView()
        } dock: { scroll in
            ComposerDock {
                // What Nook could do next for its answer, above the box as on the Mac.
                if let suggestion = client.shownSuggestion(digest?.suggestion) { SuggestionCard(suggestion: suggestion) }
                if likeTheMac { ImageTray(images: $images) }
                VStack(spacing: 0) {
                    // Questions that wait in line on the Mac for the answer Nook is writing, in a tray on top of the box
                    // as the Mac's composer shows them, not as messages already sent.
                    if let queued = digest?.queued, !queued.isEmpty {
                        ComposerTray(edge: .top) { QueuedQuestionsStrip(questions: queued) }
                    }
                    SessionComposer(text: $text, prompt: lines.isEmpty && waiting.isEmpty ? "Ask Nook" : "Ask a follow-up or reply…",
                                    canSend: client.brainReady, sending: sending && !likeTheMac,
                                    allowsEmpty: !images.isEmpty, busy: busy, onStop: stop, focus: $composing,
                                    showsControls: composing || !text.isEmpty,
                                    attach: likeTheMac
                                        ? ComposerAttach(attachments: Binding(get: { InboxAttachments(images: images) },
                                                                              set: { images = $0.images }))
                                        : nil,
                                    onSend: {
                        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        text = ""
                        scroll.scrollToEnd()
                        send(question)
                    }) {
                        // The Mac's model, access and sources, as under its Nook box.
                        NookComposerChoices(conversation: id)
                    }
                    .keepsDraft($text, for: id.map { .nookChat($0) } ?? .newNookChat)
                    .animation(Theme.reveal, value: composing || !text.isEmpty)
                    .zIndex(1)
                }
            }
            .readingColumn()
        }
        // Nook's chat takes words only: a dropped link or text lands in the box.
        .composerDrop(text: $text)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { SheetTitle(title: title, subtitle: "Nook") }
            if likeTheMac, let digest {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        NookChatMenuItems(chat: digest, menu: $menu, offersRetry: lines.contains { !$0.fromNook })
                    } label: {
                        Image(icon: "ellipsis").font(Theme.font(15, .semibold)).foregroundStyle(Theme.textSecondary)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("More actions")
                }
            }
        }
        .nookChatMenu($menu)
        // The composer's choices for this chat (its sources are its own), again when it becomes a chat of its own.
        .task(id: id) { await client.loadNookComposer(conversation: id) }
        // Deleted from its own menu: the conversation is gone, so is its screen.
        .onChange(of: menu.deleted) { _, deleted in if deleted != nil, deleted == id { dismiss() } }
        .screen()
        .onAppear {
            guard !promptSent, !prompt.isEmpty else { return }
            promptSent = true
            send(prompt)
        }
        // The question that waited went: this screen becomes that chat.
        .onChange(of: waitingFor.flatMap { client.askedConversations[$0] }) { _, created in
            guard let created else { return }
            id = created
            waitingFor = nil
        }
        // Live from a Mac that sends the open conversation by itself (`liveConversation`): Nook's words show as it writes
        // them. Otherwise, or while the connection is down, asked for: quick while Nook writes, slow while it waits for
        // you. A new chat starts the loop once it has an id.
        .task(id: id) {
            guard let id else { return }
            while !Task.isCancelled {
                if client.conversationIsLive, await client.watchConversation(id, owner: watchOwner) {
                    while !Task.isCancelled, client.conversationIsLive {
                        try? await Task.sleep(for: .seconds(2))
                        // An answer that went quiet on a shaky connection: asked again from where the phone is.
                        if client.conversationStalled(id) { break }
                    }
                    continue
                }
                await client.loadChat(id)
                let writing = client.chatLines[id]?.last?.streaming == true
                try? await Task.sleep(for: .seconds(writing ? 1.5 : 6))
            }
        }
        .onDisappear { if let id { Task { await client.unwatchConversation(id, owner: watchOwner) } } }
    }


    private func send(_ question: String) {
        let pictures = images
        guard !question.isEmpty || !pictures.isEmpty else { return }
        sending = true
        images = []
        Haptics.tap()
        Task {
            switch await client.ask(question, in: id, images: pictures) {
            case .asked(let created):
                id = created
            case .waiting(let request):
                // Kept on the phone until the Mac answers; a new chat gets its id once the Mac took the question.
                if id == nil { waitingFor = request }
            case .refused:
                // Not sent: keep the text and the pictures so nothing is lost.
                text = question
                images = pictures
            }
            sending = false
        }
    }

    private var stop: (() -> Void)? {
        guard let id else { return nil }
        return { Task { await client.stopChat(id) } }
    }
}

/// A message in a Nook chat, on the same `TranscriptUserMessage` and `TranscriptReply` as an agent's conversation, so
/// both read alike, as on the Mac.
struct ChatLineView: View {
    let line: ChatLine
    let conversation: String?

    var body: some View {
        if line.fromNook {
            if line.text.isEmpty, line.streaming {
                ThinkingLine(status: line.status)
            } else {
                TranscriptReply(text: line.text, date: Date(timeIntervalSince1970: line.date), failed: line.failed,
                                footer: !line.streaming) {
                    if let plan = line.plan {
                        ChatPlanCardView(plan: plan, conversation: conversation, messageID: line.id)
                    }
                    if let mails = line.mails, !mails.isEmpty {
                        ForEach(mails) { mail in
                            ChatMailCardView(mail: mail, conversation: conversation)
                        }
                    }
                    if line.onMac {
                        Label {
                            Text("Nook made a chart or page: see it on your Mac.").foregroundStyle(Theme.textStrong)
                        } icon: {
                            Image(icon: "laptopcomputer").foregroundStyle(Theme.amber)
                        }
                        .font(Theme.TextStyle.detail)
                        .card(padding: Theme.Spacing.lg)
                    }
                }
            }
        } else {
            TranscriptUserMessage(text: line.text)
        }
    }
}

/// Interactive action plan card inside a Nook chat message (`CompanionFeature.actionCards`).
private struct ChatPlanCardView: View {
    @EnvironmentObject private var client: CompanionClient
    let plan: ChatPlanCard
    let conversation: String?
    let messageID: String
    @State private var busy = false

    private var canAct: Bool { conversation != nil && !client.isOffline && !busy }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(icon: "checklist").foregroundStyle(Theme.iris)
                Text("Action plan").font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: Theme.Spacing.sm)
                statusBadge
            }
            ForEach(plan.steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                    Image(icon: stepSymbol(step.state))
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(stepColor(step.state))
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        Text(verbatim: step.text)
                            .font(Theme.TextStyle.body)
                            .foregroundStyle(step.included ? Theme.paper : Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = step.detail, !detail.isEmpty {
                            Text(verbatim: detail)
                                .font(Theme.TextStyle.caption)
                                .foregroundStyle(Theme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if let summary = plan.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(Theme.TextStyle.detail)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if plan.state == "waiting" || plan.state == "failed" {
                HStack(spacing: Theme.Spacing.sm) {
                    if plan.canRun {
                        Button { trigger(.planRun) } label: {
                            Label(plan.state == "failed" ? String(localized: "Retry") : String(localized: "Approve & Run"),
                                  systemImage: "play.fill")
                                .font(Theme.TextStyle.label).foregroundStyle(Theme.onIris)
                                .padding(.horizontal, Theme.Spacing.lg).frame(minHeight: 36)
                                .background(Capsule().fill(Theme.iris))
                        }
                        .buttonStyle(PressFade())
                        .disabled(!canAct)
                    }
                    Button { trigger(.planCancel) } label: {
                        Text("Cancel")
                            .font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, Theme.Spacing.lg).frame(minHeight: 36)
                            .background(Capsule().strokeBorder(Theme.hairline))
                    }
                    .buttonStyle(PressFade())
                    .disabled(!canAct)
                }
                if plan.needsFullControl == true {
                    Text("Enable Full Control in Nook Settings on your Mac to run plans from this iPhone.")
                        .font(Theme.TextStyle.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(Theme.field, radius: Theme.Radius.card)
        .onChange(of: plan.state) { _, _ in busy = false }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch plan.state {
        case "running":
            HStack(spacing: Theme.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text("Running…").font(Theme.TextStyle.caption).foregroundStyle(Theme.blue)
            }
        case "done":
            Text("Done").font(Theme.TextStyle.caption).foregroundStyle(Theme.mint)
        case "failed":
            Text("Failed").font(Theme.TextStyle.caption).foregroundStyle(Theme.coral)
        case "cancelled":
            Text("Cancelled").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
        default:
            Text("Waiting").font(Theme.TextStyle.caption).foregroundStyle(Theme.amber)
        }
    }

    private func stepSymbol(_ state: String) -> String {
        switch state {
        case "done", "verified": return "checkmark.circle.fill"
        case "running": return "circle.dotted"
        case "failed": return "exclamationmark.triangle.fill"
        case "skipped", "duplicate": return "minus.circle"
        default: return "circle"
        }
    }

    private func stepColor(_ state: String) -> Color {
        switch state {
        case "done", "verified": return Theme.mint
        case "running": return Theme.blue
        case "failed": return Theme.coral
        default: return Theme.textTertiary
        }
    }

    private func trigger(_ action: ChatConfirmAction) {
        guard let conversation else { return }
        busy = true
        if action == .planRun { Haptics.success() } else { Haptics.tap() }
        Task {
            _ = await client.confirmChat(conversation: conversation, item: messageID, action: action)
            busy = false
        }
    }
}

/// Interactive mail draft card inside a Nook chat message (`CompanionFeature.actionCards`).
private struct ChatMailCardView: View {
    @EnvironmentObject private var client: CompanionClient
    let mail: ChatMailCard
    let conversation: String?
    @State private var busy = false

    private var canAct: Bool { conversation != nil && !client.isOffline && !busy }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(icon: "envelope").foregroundStyle(Theme.iris)
                Text("Mail draft").font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: Theme.Spacing.sm)
                statusBadge
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(verbatim: "To: \(mail.to)")
                    .font(Theme.TextStyle.caption).foregroundStyle(Theme.textSecondary)
                if let cc = mail.cc, !cc.isEmpty {
                    Text(verbatim: "Cc: \(cc)")
                        .font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
                }
                if !mail.subject.isEmpty {
                    Text(verbatim: mail.subject)
                        .font(Theme.TextStyle.label).foregroundStyle(Theme.paper)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !mail.body.isEmpty {
                    Text(verbatim: mail.body)
                        .font(Theme.TextStyle.detail).foregroundStyle(Theme.textStrong)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error = mail.error, !error.isEmpty {
                Text(verbatim: error)
                    .font(Theme.TextStyle.caption).foregroundStyle(Theme.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mail.state == "draft" || mail.state == "failed" {
                HStack(spacing: Theme.Spacing.sm) {
                    if mail.canSend {
                        Button { trigger(.mailSend) } label: {
                            Label(mail.state == "failed" ? String(localized: "Retry") : String(localized: "Send"),
                                  systemImage: "paperplane.fill")
                                .font(Theme.TextStyle.label).foregroundStyle(Theme.onIris)
                                .padding(.horizontal, Theme.Spacing.lg).frame(minHeight: 36)
                                .background(Capsule().fill(Theme.iris))
                        }
                        .buttonStyle(PressFade())
                        .disabled(!canAct)
                    }
                    Button { trigger(.mailDismiss) } label: {
                        Text("Dismiss")
                            .font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, Theme.Spacing.lg).frame(minHeight: 36)
                            .background(Capsule().strokeBorder(Theme.hairline))
                    }
                    .buttonStyle(PressFade())
                    .disabled(!canAct)
                }
                if mail.needsFullControl == true {
                    Text("Enable Full Control in Nook Settings on your Mac to send mail from this iPhone.")
                        .font(Theme.TextStyle.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(Theme.field, radius: Theme.Radius.card)
        .onChange(of: mail.state) { _, _ in busy = false }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch mail.state {
        case "sending":
            HStack(spacing: Theme.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text("Sending…").font(Theme.TextStyle.caption).foregroundStyle(Theme.blue)
            }
        case "sent":
            Text("Sent").font(Theme.TextStyle.caption).foregroundStyle(Theme.mint)
        case "opened":
            Text("Opened").font(Theme.TextStyle.caption).foregroundStyle(Theme.mint)
        case "dismissed":
            Text("Dismissed").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
        case "failed":
            Text("Failed").font(Theme.TextStyle.caption).foregroundStyle(Theme.coral)
        default:
            Text("Draft").font(Theme.TextStyle.caption).foregroundStyle(Theme.amber)
        }
    }

    private func trigger(_ action: ChatConfirmAction) {
        guard let conversation else { return }
        busy = true
        if action == .mailSend { Haptics.success() } else { Haptics.tap() }
        Task {
            _ = await client.confirmChat(conversation: conversation, item: mail.id, action: action)
            busy = false
        }
    }
}

/// Nook at work: its mark, a live dot, and what it is doing.
private struct ThinkingLine: View {
    let status: String

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            NookMark(size: 22)
            Text(status.isEmpty ? String(localized: "Thinking…") : status)
                .font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary)
            PulseDot(color: Theme.textSecondary, size: 5)
        }
    }
}

/// The questions that wait for the answer Nook is writing, in the tray over the composer, as the Mac lists them.
struct QueuedQuestionsStrip: View {
    let questions: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text("Waits for this answer").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
            ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                    Image(icon: "clock").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
                    Text(verbatim: question).font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

// MARK: Nook's composer choices

/// The Mac's row under Nook's box (`CompanionFeature.nookComposer`): the model Nook thinks with, what it may do by
/// itself, and the sources it reads, each a quiet pill opening its list. Changes go to the Mac at your tap; without
/// *operate* the pills show but do not open. Nook's widest access is shown and chosen at the Mac only.
struct NookComposerChoices: View {
    @EnvironmentObject private var client: CompanionClient
    let conversation: String?

    var body: some View {
        if let digest = client.nookComposer {
            let changes = client.allows(.operate) && !client.isOffline
            modelMenu(digest).disabled(!changes || digest.models.isEmpty)
            ComposerDivider()
            accessMenu(digest).disabled(!changes)
            ComposerDivider()
            scopeMenu(digest).disabled(!changes)
        }
    }

    private func modelMenu(_ digest: NookComposerDigest) -> some View {
        ComposerDropdown(title: "Model") {
            // The chosen model's own name, short as the Mac's narrow composer shows it.
            ComposerPill(symbol: "cpu", text: digest.models.first { $0.chosen }?.title ?? digest.model).frame(maxWidth: 140)
        } content: {
            let groups = digest.models.reduce(into: [String]()) { if !$0.contains($1.group ?? "") { $0.append($1.group ?? "") } }
            ForEach(groups, id: \.self) { group in
                if !group.isEmpty { DropdownHeader(title: LocalizedStringKey(group)) }
                ForEach(digest.models.filter { ($0.group ?? "") == group }) { model in
                    DropdownRow(title: model.title, chosen: model.chosen) { set(.model, model.id) }
                }
            }
        }
        .accessibilityLabel("Model")
        .accessibilityValue(Text(verbatim: digest.model))
    }

    private func accessMenu(_ digest: NookComposerDigest) -> some View {
        let chosen = digest.accesses.first { $0.chosen }
        return ComposerDropdown(title: "What Nook may do by itself") {
            // Its symbol and its short name say the level (on the Mac the symbol alone, where a pointer shows its name).
            ComposerPill(symbol: Self.accessSymbol(digest.access), text: chosen?.title ?? "",
                         tint: digest.access == "more" ? Theme.coral : nil)
                .frame(maxWidth: 150)
        } content: {
            ForEach(digest.accesses) { level in
                DropdownRow(symbol: Self.accessSymbol(level.id), title: level.title, detail: level.detail, chosen: level.chosen,
                            disabledReason: level.macOnly == true && !level.chosen
                                ? String(localized: "Choose this on your Mac.") : nil) {
                    set(.access, level.id)
                }
            }
        }
        .accessibilityLabel("What Nook may do by itself")
        .accessibilityValue(Text(verbatim: chosen?.title ?? ""))
    }

    private func scopeMenu(_ digest: NookComposerDigest) -> some View {
        ComposerDropdown(title: "Sources") {
            // The sources in a few words ("All sources", or the ones you limited it to), so the choice says what it is.
            ComposerPill(symbol: "line.3.horizontal.decrease", text: digest.scope,
                         tint: digest.restricted ? Theme.iris : nil)
                .frame(maxWidth: 150)
        } content: {
            DropdownRow(symbol: "sparkles", title: String(localized: "Automatic: all relevant sources"), chosen: !digest.restricted) {
                set(.automatic, "")
            }
            DropdownHeader(title: "Only these sources")
            ForEach(digest.only) { source in
                DropdownRow(title: source.title, chosen: source.chosen) { set(.only, source.id, on: !source.chosen) }
            }
            DropdownHeader(title: "Never use")
            ForEach(digest.never) { source in
                DropdownRow(title: source.title, chosen: source.chosen) { set(.never, source.id, on: !source.chosen) }
            }
        }
        .accessibilityLabel("Sources")
        .accessibilityValue(Text(verbatim: digest.scope))
    }

    private func set(_ change: NookComposerChange, _ item: String, on: Bool = true) {
        Task { await client.setNookComposer(change, item: item, on: on, conversation: conversation) }
    }

    /// The Mac's symbols for Nook's access levels (`NookAccess.symbol`).
    static func accessSymbol(_ id: String) -> String {
        switch id {
        case "small": return "hand.tap"
        case "more": return "lock.open"
        default: return "lock"
        }
    }
}
