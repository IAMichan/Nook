import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Combine

/// One chat in the Chats tab, the same for every app: a chat in the shared inbox (`InboxThread`), whichever bridge or
/// notification brought it (WhatsApp through the linked phone, Telegram, Slack, Messages, the chat helper's networks…).
struct ChatsEntry: Identifiable, Equatable, Sendable {
    /// The `InboxThread` id.
    let id: String
    /// The app's source id ("telegram").
    let app: String
    let name: String
    /// The newest message, with who wrote it in a group ("Jan: dinner?"). While you search, the newest one that matched.
    var preview: String
    /// The icon in front of the newest message: what came with it (a photo, a voice message, a poll, a call), as chat
    /// apps mark it in their list (`InboxMessage.summarySymbol`); nil for plain text.
    var previewSymbol: String? = nil
    /// Who wrote the newest message as `preview` starts with it ("Jan", "You"), so the icon goes after the name; nil when
    /// `preview` names no one.
    var previewSender: String? = nil
    let last: Date
    /// Where the chat stands, the same for every app: something new, read in Nook only, or read in the app too.
    let read: ChatReadState
    /// The newest message is your own: nothing in it waits to be read, its ticks say how far it got.
    var lastIsMine = false
    /// Nook knows where the chat stands in its app; when not (a WhatsApp gateway that counts nothing), the row shows no
    /// mark rather than a wrong one.
    var readKnown = true
    /// The newest message is yours: how far it got (sent, delivered, read), as far as its app says. Nil for theirs, and
    /// for every chat collected from notifications, which only ever show what came in.
    var ticks: BubbleTicks? = nil
    /// A group's other people by name, when its app lists them: the chat's header says how many and lists them.
    var members: [String]? = nil
    /// What its app says about the chat itself: a group's description and admins, a person's bio (`ChatInfoButton`).
    var profile: ChatProfile? = nil
    /// The phone number behind a private chat, to find its photo in Contacts, when its app gives one. Nil for a group
    /// and for a chat matched by name.
    var handle: String? = nil
    /// The chat's own picture from its app (a group's, a channel's, a person's), which goes before Contacts.
    var avatar: String? = nil
    /// The account the chat is in, by its name (the one linked account when its app has a single one).
    var account: String? = nil
    /// Whether the row names `account`: only while the list holds chats of more than one account of its app. With one
    /// account the same name on every row ("Privé", your own Instagram name) only took room from the time.
    var showsAccount = true
    /// Muted in Nook, or in its app while Nook follows the app (`ChatNoticeRules`): its row says so and its count goes
    /// grey, as chat apps draw a muted chat, so the amber stays for what waits on you.
    var muted = false
    /// The chat's own id in its app, when its app gives one (`InboxThread.chatID`).
    var chatID: String? = nil
    /// Person, group, status or channel, when its app says (`InboxThread.kind`).
    var kind: ChatKind? = nil
    /// You pinned the chat in Nook (`ChatPins`): it stays on top of the list, under "Pinned", for every app.
    var pinned = false

    /// New messages here.
    var unread: Int { read.count }
    /// Read in Nook but still unread in the app itself: "Mark as read in <app>" can still pass it on.
    var waitsInApp: Bool { read == .readInNook }
    /// Whether the row shows where the chat stands: what is new, or read in Nook but not yet in the app. Not while the
    /// newest message is yours, and not for a chat read everywhere: nothing is left to do, and its two ticks looked like
    /// the delivery ticks of your own message in front of the preview.
    var showsReadMark: Bool { read.isUnread || (readKnown && !lastIsMine && waitsInApp) }
    /// The list it shows in: the status updates of an app's contacts (WhatsApp's status@broadcast) under the app's
    /// Status tab, the channels you follow (WhatsApp's newsletters) under its Channels tab, never between its chats. A
    /// mail app's automated mail (`ChatKind.channel` there too) stays with the mail: it is still mail in your inbox.
    var listKind: ChatsListKind {
        switch kind {
        case .status: return .status
        case .channel where !MailChatData.apps.contains(app): return .channels
        case .person, .group, .channel, nil: return .chats
        }
    }
}

/// Which of the chosen app's lists shows: its chats, the status updates of its contacts, or the channels it follows.
/// Every app whose bridge says a chat is a status or a channel (`ChatKind`) gets that tab; the list of every app together
/// shows chats only.
enum ChatsListKind: String, CaseIterable, Hashable, Sendable {
    case chats
    case status
    case channels

    var title: String { tr("chats.kind." + rawValue) }

    func shows(_ entry: ChatsEntry) -> Bool { entry.listKind == self }
}

/// What the Chats tab opens on when another place sends you there: one app's chats, one chat, or a search.
struct ChatsFocus: Equatable {
    /// The `ChatsEntry` id to select.
    var chat: String?
    /// The app's source id to filter on.
    var app: String?
    var query = ""
    /// The message the chat opens on (a search hit in it): scrolled to and lit for a moment.
    var message: String?
}

extension ChatsEntry {
    /// Every chat that shows (`ChatCaptureService.isShown`), the ones you pinned first, then newest first, the same way
    /// for every app. The Chats tab and the iPhone companion read the same list.
    /// `row` makes a chat's row; the Chats tab passes one that keeps the rows of chats that did not change.
    @MainActor
    static func all(capture: ChatCaptureService, row: ((InboxThread) -> ChatsEntry)? = nil) -> [ChatsEntry] {
        // A message you deleted for yourself is no chat's newest line either.
        let hidden = ChatHiddenMessages.shared
        // One chat, one row: an app that names the same chat twice (a chat without a topic is named after whoever wrote
        // last) leaves two threads holding the same messages. The one a bridge reads stays (it keeps getting the new
        // messages and the app's own name), else the fuller one. A chat its app knows by an id is never named twice, and
        // two of them may share a message (one group in two linked WhatsApp accounts): they stay two rows.
        var keeper: [String: InboxThread] = [:]
        let threads = capture.inbox.sorted.filter(capture.isShown)
        for thread in threads {
            guard thread.chatID == nil, let id = thread.messages.last?.id else { continue }
            let key = thread.app + "|" + id
            if let kept = keeper[key], !ChatsEntry.isBetter(thread, than: kept) { continue }
            keeper[key] = thread
        }
        var entries: [ChatsEntry] = []
        for thread in threads {
            if thread.chatID == nil, let id = thread.messages.last?.id, keeper[thread.app + "|" + id]?.id != thread.id { continue }
            entries.append(row?(thread) ?? entry(thread, hidden: hidden))
        }
        // An app's account is named on its rows only while the list holds chats of more than one of its accounts.
        var accounts: [String: Set<String>] = [:]
        for entry in entries { if let account = entry.account { accounts[entry.app, default: []].insert(account) } }
        for index in entries.indices where (accounts[entries[index].app]?.count ?? 0) < 2 {
            entries[index].showsAccount = false
        }
        return entries.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            return a.last != b.last ? a.last > b.last : a.id < b.id
        }
    }

    /// Muted in Nook, or in its app while Nook's choice for it is automatic.
    @MainActor
    static func isMuted(_ thread: InboxThread) -> Bool {
        switch ChatNoticeRulesStore.shared.rules.mode(for: thread.id) {
        case .muted: return true
        case .loud: return false
        case .automatic: return thread.mutedInApp == true
        }
    }

    /// One chat as a row.
    @MainActor
    static func entry(_ thread: InboxThread, hidden: ChatHiddenMessages? = nil) -> ChatsEntry {
        let hidden = hidden ?? .shared
        let newest = hidden.visible(thread.messages, in: thread.id) { $0.id }.last
        // Someone's emoji on a message after the newest one says more than that message itself.
        let reaction = thread.newestReaction
        let preview = reaction.map { $0.line(who: thread.isGroup ? shortSender($0.person) : "") } ?? newest.map(line) ?? ""
        let receipts = ChatReceipts.filled(thread.messages.map { ($0.isMine, $0.receipt) }, private: thread.isPrivate)
        let ticks = reaction != nil ? nil
            : ChatReceipts.newest(receipts, ids: thread.messages.map(\.id), shown: newest?.id).map(BubbleTicks.init)
        // A chat that was read in Nook is known to stand where Nook says, whatever its app tells.
        let readKnown = thread.readKnown != false || thread.readInNook != nil
        // Dated by what the line shows (`InboxThread.last`), so the row's time and its place in the list match its line.
        let last = newest.map { max($0.date, reaction?.date ?? .distantPast) } ?? thread.last
        let shown = reaction == nil ? newest : nil
        return ChatsEntry(id: thread.id, app: thread.app, name: thread.name, preview: preview,
                          previewSymbol: shown?.summarySymbol, previewSender: shown.flatMap(sender),
                          last: last, read: thread.readState,
                          lastIsMine: reaction == nil && newest?.isMine ?? false, readKnown: readKnown, ticks: ticks,
                          members: thread.members, profile: thread.profile, handle: thread.handle, avatar: thread.avatar,
                          account: thread.account ?? ChatLinker.shared.accountName(for: thread.app), muted: isMuted(thread),
                          chatID: thread.chatID, kind: thread.kind, pinned: ChatPins.shared.isPinned(thread.id))
    }

    /// Of two threads holding the same newest message, the one to show: the one a bridge reads, else the fuller one.
    static func isBetter(_ thread: InboxThread, than other: InboxThread) -> Bool {
        let (bridged, otherBridged) = (thread.bridged == true, other.bridged == true)
        if bridged != otherBridged { return bridged }
        return thread.messages.count > other.messages.count
    }

    /// Who wrote in a group, as a chat list says it: the first name ("Henco" for "Henco Hendriksen"), so the message
    /// itself keeps the room. A phone number or a one-word name stays whole.
    static func shortSender(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("+"), let first = trimmed.split(separator: " ").first, first.count >= 2,
              first.count < trimmed.count, first.first?.isLetter == true else { return trimmed }
        return String(first)
    }

    /// A message as one line in the list, with who wrote it in a group ("Jan: dinner?").
    static func line(_ message: InboxMessage) -> String {
        guard let who = sender(message) else { return message.summary }
        return "\(who): \(message.summary)"
    }

    /// Who a message's line in the list names in front of it: you, or the first name of who wrote it in a group.
    static func sender(_ message: InboxMessage) -> String? {
        let who = message.isMine ? tr("chat.you") : shortSender(message.sender)
        return who.isEmpty ? nil : who
    }

    /// How well the chat's own name, or one of its people, answers a search, best first: the name itself (0), a word of
    /// it that starts with it (1), anywhere in the name (2), one of its people (3). Nil when only its messages hold it,
    /// so a search for "Noah" shows the chat with Noah above the chats where someone wrote his name.
    func nameRank(_ needle: String) -> Int? {
        ChatListSearch.nameRank(name: name, members: members, needle: needle)
    }

    /// Search results in their order: the chats found by their name on top, best match first and then the newest,
    /// the ones found by a message after them as they came. Shared by the Chats tab and the phone's search.
    static func rankedForSearch(_ found: [ChatsEntry], needle: String) -> [ChatsEntry] {
        let ranked = found.map { (entry: $0, rank: $0.nameRank(needle)) }
        let named = ranked.filter { $0.rank != nil }.sorted { a, b in
            if a.rank != b.rank { return a.rank! < b.rank! }
            return a.entry.last != b.entry.last ? a.entry.last > b.entry.last : a.entry.id < b.entry.id
        }
        return named.map(\.entry) + ranked.filter { $0.rank == nil }.map(\.entry)
    }

    /// The chat list searched with an incremental pre-folded index (`ChatListSearchIndex`): chats found by their name
    /// or members first (best match, then newest), followed by preview and message-history matches in their order.
    /// Used by the phone's search (`CompanionServer.inboxSearch`) on top of the same index format as the Chats tab.
    @MainActor
    static func search(_ needle: String, capture: ChatCaptureService) -> [ChatsEntry] {
        let entries = all(capture: capture)
        let items = entries.map { ChatListSearchIndex.Item(id: $0.id, name: $0.name, preview: $0.preview, members: $0.members) }
        let matches = companionSearchIndex.search(needle, items: items, threads: capture.inbox.threads)
        let byID = Dictionary(entries.map { ($0.id, $0) }) { first, _ in first }
        var named: [(entry: ChatsEntry, rank: Int)] = []
        var rest: [ChatsEntry] = []
        for match in matches {
            guard var entry = byID[match.id] else { continue }
            if let message = match.message {
                entry.preview = Self.line(message)
                entry.previewSymbol = message.summarySymbol
                entry.previewSender = Self.sender(message)
            }
            if let rank = match.nameRank { named.append((entry, rank)) } else { rest.append(entry) }
        }
        named.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            return a.entry.last != b.entry.last ? a.entry.last > b.entry.last : a.entry.id < b.entry.id
        }
        return named.map(\.entry) + rest
    }

    @MainActor
    private static var companionSearchIndex = ChatListSearchIndex()
}

/// `ChatsEntry.all`, made once and asked many times: the tab asks for it a dozen times while it draws (the list, the
/// filters, the counts, the open chat), and making it goes through every chat. Kept across redraws and forgotten as soon
/// as something it is made of changes (WhatsApp, the other chats, the chat helper's links, the language), so a redraw
/// for anything else (the panel, contact photos, the app model) does not go through every chat again.
@MainActor
final class ChatsEntryMemo {
    private var entries: [ChatsEntry]?
    /// Goes up whenever `entries` is rebuilt, so search knows when the underlying chat list changed.
    private(set) var version = 0
    /// The inbox the list was made from (`ChatCaptureService.inboxRevision`). `objectWillChange` comes before a change:
    /// a list made again in that moment is of the chats as they were, and nothing would forget it after.
    private var revision: Int?
    private var watching: [AnyCancellable] = []
    /// What of WhatsApp's linked accounts and the chat helper decides which chats show (`ChatCaptureService.isShown`)
    /// and the account names the helper's chats carry, as they were when `entries` was made. Asked at each read instead
    /// of following their changes: they publish for every picture, name, read mark and send, and each made the whole
    /// list again while you scrolled it.
    private var visibility: [String] = []
    /// Each chat's row with the thread it was made from. When only the chats change (a bridge read, the line of a chat
    /// that scrolled into view coming in), the rows of the chats that stayed the same are kept: making every row again
    /// goes through every message of every chat, and that came on top of each new line while you scrolled. Forgotten
    /// whenever anything else a row is made of changes (the language, hidden messages, the accounts).
    private var rows: [String: (thread: InboxThread, entry: ChatsEntry)] = [:]

    private static func visibility() -> [String] {
        WhatsAppAccounts.shared.links.map { "\($0.account):\($0.holdsChats)" } + ["\(ChatHelper.linked("whatsapp"))"]
            + ChatLinker.shared.networks.map { "\($0.app):\($0.accounts.map(\.name).joined(separator: ","))" }
    }

    func entries(capture: ChatCaptureService) -> [ChatsEntry] {
        let visibility = Self.visibility()
        if visibility != self.visibility {
            entries = nil
            rows = [:]
        }
        if let entries, revision == capture.inboxRevision { return entries }
        self.visibility = visibility
        if watching.isEmpty {
            // The chats themselves: only the list is made again, from the rows of the chats that did not change. Not the
            // rest of the service (its status, each bridge's last problem): those change with every bridge read and
            // would make the whole list again while you scroll it.
            // perf: only forgets the list (no state is written back), and every change to the chats must reach it.
            let inbox = capture.$inbox.sink { [weak self] _ in MainActor.assumeIsolated { self?.entries = nil } }
            // Which chats show also follows which apps are on, the chats you hid and the notice rules; the rows follow
            // the language and the messages you hid.
            let changes: [AnyPublisher<Void, Never>] = [
                capture.$sources.map { _ in () }.eraseToAnyPublisher(),
                I18n.shared.objectWillChange.eraseToAnyPublisher(),
                ChatHiddenMessages.shared.objectWillChange.eraseToAnyPublisher(),
                ChatPins.shared.objectWillChange.eraseToAnyPublisher(),
                ChatNoticeRulesStore.shared.objectWillChange.eraseToAnyPublisher(),
            ]
            // perf: only forgets the list (no state is written back), and every change must reach it.
            watching = [inbox] + changes.map { $0.sink { [weak self] _ in MainActor.assumeIsolated {
                self?.entries = nil
                self?.rows = [:]
            } } }
        }
        var kept: [String: (thread: InboxThread, entry: ChatsEntry)] = [:]
        let made = ChatsEntry.all(capture: capture) { thread in
            let entry = self.rows[thread.id].flatMap { $0.thread == thread ? $0.entry : nil } ?? ChatsEntry.entry(thread)
            kept[thread.id] = (thread, entry)
            return entry
        }
        // Only the chats that show: a chat gone from the list lets go of its messages here too.
        rows = kept
        entries = made
        revision = capture.inboxRevision
        version &+= 1
        return made
    }
}

/// Live text typed into the Chats search field: held outside `ChatsTab` so each keystroke redraws only the field
/// itself (`Observing`), never the sidebar, the list or the open chat.
@MainActor
final class ChatsSearchInput: ObservableObject {
    @Published var text: String
    init(text: String) { self.text = text }
}

/// The latest off-main-thread search result for the Chats list: observed only by the list rows (`Observing`), so
/// updating search results never redraws the sidebar, header, search field or open chat.
@MainActor
final class ChatsSearchOutput: ObservableObject {
    struct Result: Equatable, Sendable {
        var needle: String
        var entries: [ChatsEntry]
        var sections: [ChatsSection]
    }

    @Published private(set) var result: Result?

    func set(_ value: Result?) {
        guard result != value else { return }
        result = value
    }
}

/// Runs Chats list searches off the main thread, keeping one incremental `ChatListSearchIndex` across keystrokes so
/// typing never blocks the UI thread or re-folds unchanged message histories.
private actor ChatsSearchWorker {
    private var index = ChatListSearchIndex()

    struct Request: Sendable {
        var needle: String
        var all: [ChatsEntry]
        var filter: String?
        var account: String?
        var listKind: ChatsListKind
        var view: ChatsView
        var selection: String?
        var kept: Set<String>
        var day: Date
        var threads: [String: InboxThread]
        var language: AppLanguage
    }

    func search(_ request: Request) -> ChatsSearchOutput.Result {
        let inApp: [ChatsEntry]
        if let filter = request.filter {
            let chosen = request.account
            let filtered = request.all.filter {
                $0.app == filter && (chosen == nil || $0.account == chosen) && request.listKind.shows($0)
            }
            inApp = chosen == nil ? filtered : filtered.map { var entry = $0; entry.showsAccount = false; return entry }
        } else {
            inApp = request.all.filter { request.listKind.shows($0) }
        }
        let items = inApp.map { ChatListSearchIndex.Item(id: $0.id, name: $0.name, preview: $0.preview, members: $0.members) }
        let matches = index.search(request.needle, items: items, threads: request.threads, language: request.language)
        let byID = Dictionary(inApp.map { ($0.id, $0) }) { first, _ in first }
        var named: [(entry: ChatsEntry, rank: Int)] = []
        var rest: [(entry: ChatsEntry, group: ChatsGroup)] = []
        let days = ChatsGroup.Days(now: request.day)
        for match in matches {
            guard var entry = byID[match.id] else { continue }
            guard request.view.shows(entry.read) || entry.id == request.selection || request.kept.contains(entry.id) else { continue }
            if let message = match.message {
                entry.preview = ChatsEntry.line(message)
                entry.previewSymbol = message.summarySymbol
                entry.previewSender = ChatsEntry.sender(message)
            }
            if let rank = match.nameRank {
                named.append((entry, rank))
            } else {
                rest.append((entry, days.group(of: entry)))
            }
        }
        named.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            return a.entry.last != b.entry.last ? a.entry.last > b.entry.last : a.entry.id < b.entry.id
        }
        rest.sort { a, b in
            if a.group != b.group { return a.group < b.group }
            return a.entry.last != b.entry.last ? a.entry.last > b.entry.last : a.entry.id < b.entry.id
        }
        var sections: [ChatsSection] = []
        if !named.isEmpty {
            sections.append(ChatsSection(group: .named, entries: named.map(\.entry)))
        }
        for item in rest {
            if sections.last?.group == item.group {
                sections[sections.count - 1].entries.append(item.entry)
            } else {
                sections.append(ChatsSection(group: item.group, entries: [item.entry]))
            }
        }
        let entries = named.map(\.entry) + rest.map(\.entry)
        return ChatsSearchOutput.Result(needle: request.needle, entries: entries, sections: sections)
    }

    func release() {
        index.removeAll()
    }
}

/// Coordinates debounced off-main-thread search for `ChatsTab` without making `ChatsTab` observe every keystroke.
@MainActor
final class ChatsSearchController {
    struct Scope: Equatable {
        var entriesVersion: Int
        var inboxRevision: Int
        var filter: String?
        var account: String?
        var listKind: ChatsListKind
        var view: ChatsView
        var selection: String?
        var kept: Set<String>
        var day: Date
    }

    let input: ChatsSearchInput
    let output = ChatsSearchOutput()
    private let worker = ChatsSearchWorker()
    private var task: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var generation = 0
    private var lastKey: (needle: String, scope: Scope)?

    /// Brief pause that folds a burst of keystrokes into one off-main-thread search while keeping typing instantaneous.
    private static let typingPause: Duration = .milliseconds(45)
    /// How long the pre-folded thread cache stays warm after search is cleared or the tab closes.
    private static let idleRelease: Duration = .seconds(300)

    init(initial: String) {
        input = ChatsSearchInput(text: initial)
    }

    var trimmedQuery: String { input.text.trimmingCharacters(in: .whitespaces) }

    func run(all: [ChatsEntry], threads: [String: InboxThread], scope: Scope, immediate: Bool) {
        let needle = trimmedQuery
        if needle.isEmpty {
            task?.cancel()
            task = nil
            lastKey = nil
            generation &+= 1
            output.set(nil)
            scheduleRelease()
            return
        }
        releaseTask?.cancel()
        releaseTask = nil
        if let lastKey, lastKey.needle == needle, lastKey.scope == scope, output.result != nil {
            return
        }
        lastKey = (needle, scope)
        generation &+= 1
        let current = generation
        let request = ChatsSearchWorker.Request(
            needle: needle, all: all, filter: scope.filter, account: scope.account, listKind: scope.listKind,
            view: scope.view, selection: scope.selection, kept: scope.kept, day: scope.day,
            threads: threads, language: I18n.shared.currentLanguage
        )
        task?.cancel()
        task = Task { [weak self, worker] in
            if !immediate {
                try? await Task.sleep(for: Self.typingPause)
                guard !Task.isCancelled else { return }
            }
            let result = await worker.search(request)
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.output.set(result)
        }
    }

    func tabClosed() {
        task?.cancel()
        task = nil
        scheduleRelease()
    }

    private func scheduleRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [worker] in
            try? await Task.sleep(for: Self.idleRelease)
            guard !Task.isCancelled else { return }
            await worker.release()
        }
    }
}


/// The open chat's bubbles, made again only when the chat, its fetched files or the language changed. Making them goes
/// through every message (and in a group names everyone who read yours), and the chat view asks for them several times
/// on each of its many redraws.
@MainActor
final class ChatBubblesMemo {
    private enum Source: Equatable {
        case thread(InboxThread?)
    }

    private var source: Source?
    private var language: AppLanguage?
    private var bubbles: [ChatBubble] = []

    /// The memos of the chats opened last, so going back to one shows it at once instead of making its bubbles again.
    private static var recent: [(chat: String, memo: ChatBubblesMemo)] = []
    private static let recentCount = 8

    /// The memo of `chat`, the one it had when it was open lately.
    static func kept(for chat: String) -> ChatBubblesMemo {
        let memo = recent.first { $0.chat == chat }?.memo ?? ChatBubblesMemo()
        recent.removeAll { $0.chat == chat }
        recent.insert((chat, memo), at: 0)
        if recent.count > recentCount { recent.removeLast() }
        return memo
    }

    /// The chat's bubbles, made again when the chat or the language changed. The pictures of its files are not part of
    /// them: each bubble loads its own once it comes into view.
    func bubbles(_ thread: InboxThread?, make: (InboxThread?) -> [ChatBubble]) -> [ChatBubble] {
        remembered(.thread(thread)) { make(thread) }
    }

    private func remembered(_ source: Source, make: () -> [ChatBubble]) -> [ChatBubble] {
        let language = I18n.shared.currentLanguage
        if source == self.source, language == self.language { return bubbles }
        bubbles = make()
        self.source = source
        self.language = language
        return bubbles
    }
}

/// `ChatsTab.shown`, kept while what it is made of stays the same. The body, the list, its empty note and the open chat
/// each ask for it, and while you search it reads every message of every chat: once per keystroke is enough.
@MainActor
final class ChatsShownMemo {
    private struct Key: Equatable {
        var all: [ChatsEntry]
        var needle: String
        var view: ChatsView
        var filter: String?
        var account: String?
        var listKind: ChatsListKind
        var selection: String?
        var kept: Set<String>
        /// The groups go by day ("Today", "Yesterday"), so a new day sorts again.
        var day: Date

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.needle == rhs.needle && lhs.view == rhs.view && lhs.filter == rhs.filter
                && lhs.account == rhs.account && lhs.listKind == rhs.listKind
                && lhs.selection == rhs.selection && lhs.kept == rhs.kept && lhs.day == rhs.day
                && (Self.sameStorage(lhs.all, rhs.all) || lhs.all == rhs.all)
        }

        fileprivate static func sameStorage(_ a: [ChatsEntry], _ b: [ChatsEntry]) -> Bool {
            a.withUnsafeBufferPointer { lhs in
                b.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress && lhs.count == rhs.count }
            }
        }
    }

    private var key: Key?
    private var value: [ChatsEntry] = []
    /// `value` per group, in order, made with it.
    private(set) var sections: [ChatsSection] = []

    func shown(all: [ChatsEntry], needle: String, view: ChatsView, filter: String?, account: String?,
               listKind: ChatsListKind = .chats, selection: String?, kept: Set<String> = [],
               day: Date = ChatsDay.now(), make: () -> [ChatsEntry]) -> [ChatsEntry] {
        let wanted = Key(all: all, needle: needle, view: view, filter: filter, account: account, listKind: listKind,
                         selection: selection, kept: kept, day: day)
        if key == wanted { return value }
        value = make()
        key = wanted
        let days = ChatsGroup.Days()
        sections = []
        for entry in value {
            let group = days.group(of: entry, searching: needle)
            if sections.last?.group == group { sections[sections.count - 1].entries.append(entry) }
            else { sections.append(ChatsSection(group: group, entries: [entry])) }
        }
        return value
    }
}

/// The sidebar's counts (chats per view, new chats per app and per account), made again only when the chats or the
/// chosen app or account changed: the tab redraws for much else (a photo that came in, the panel around it).
@MainActor
final class ChatsCountsMemo {
    struct Counts {
        var views: [ChatsView: Int]
        var newByApp: [String: Int]
        var newByAccount: [String: Int]
        /// Status updates and channels with something new in the chosen app (and account), for the dot on their tab.
        var newByKind: [ChatsListKind: Int] = [:]
    }

    private static func sameEntries(_ a: [ChatsEntry], _ b: [ChatsEntry]) -> Bool {
        let sameBuffer = a.withUnsafeBufferPointer { lhs in
            b.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress && lhs.count == rhs.count }
        }
        return sameBuffer || a == b
    }

    private var key: (all: [ChatsEntry], filter: String?, account: String?, listKind: ChatsListKind)?
    private var value = Counts(views: [:], newByApp: [:], newByAccount: [:])

    func counts(all: [ChatsEntry], filter: String?, account: String?, listKind: ChatsListKind = .chats,
                make: () -> Counts) -> Counts {
        if let key, key.filter == filter, key.account == account, key.listKind == listKind, Self.sameEntries(key.all, all) { return value }
        value = make()
        key = (all, filter, account, listKind)
        return value
    }

    private var accountsKey: (all: [ChatsEntry], filter: String?)?
    private var accountsValue: [String] = []

    /// The chosen app's accounts: read through `shownAccount` many times per redraw, and they only change with the chats.
    func accounts(all: [ChatsEntry], filter: String?, make: () -> [String]) -> [String] {
        if let accountsKey, accountsKey.filter == filter, Self.sameEntries(accountsKey.all, all) { return accountsValue }
        accountsValue = make()
        accountsKey = (all, filter)
        return accountsValue
    }

    private var appsKey: [ChatsEntry]?
    private var appsValue: [String] = []

    /// The apps that have chats, in the sidebar's order: a grouping and a sort over every chat.
    func apps(all: [ChatsEntry], make: () -> [String]) -> [String] {
        if let appsKey, Self.sameEntries(appsKey, all) { return appsValue }
        appsValue = make()
        appsKey = all
        return appsValue
    }
}

/// Every chat in one place: WhatsApp (with a linked phone) and every other chat app on this Mac whose notifications
/// Nook collects or that Nook reads itself (Telegram, Instagram, Messenger, Signal, Messages…), all read the same way.
/// Three columns: a sidebar with the views (All chats, New, Only in Nook, Read) and the apps, the list of chats in groups
/// per day that fold shut, and the open chat with its bubbles, where it stands and its answer field. A chat you open is
/// read in Nook (which stays after a restart); "Mark as read in <app>" passes that on to the app itself.
/// Collecting is turned on in Settings › Connections › On your Mac › Chats.
struct ChatsTab: View {
    @ObservedObject var viewModel: PanelViewModel
    /// Shows the panel footer at the foot of the leftmost column (under the sidebar's views and apps), where Agents has it
    /// under its sessions, so the refresh and update button sits in the same place on every tab. A footer page (pull requests, usage) opens on Agents through it.
    var openOnAgents: ((String) -> Void)?
    /// In the main window rather than the notch: each has its own open chat, read only while that one is in sight.
    var inWindow = false
    /// In a window of its own (Chats opened in its own window): read while that window is in front.
    var ownWindow = false
    @StateObject private var panelMediaStage = ChatMediaStage()
    /// Asked, not watched: the app model changes up to four times a second while an agent works, and each change drew
    /// the whole tab again (sidebar, list, every row's menu) while you scrolled. What the tab shows from it watches it
    /// itself (`PanelFooter`); a chat's routes and abilities follow the chat services, which the tab watches.
    private var app: AppModel { AppModel.shared }
    @ObservedObject private var capture = ChatCaptureService.shared
    @ObservedObject private var whatsApp = WhatsAppAccounts.shared
    /// Who types where: each row gets its own line, so a row redraws only when its chat's line changed.
    @ObservedObject private var typing = ChatTypingCenter.shared
    /// The chats you pinned: a pin moves a chat to the top of the list at once.
    @ObservedObject private var pins = ChatPins.shared
    /// Muting, hiding or waking a chat: its row's bell and grey count, and whether it shows, change at once.
    @ObservedObject private var noticeRules = ChatNoticeRulesStore.shared
    /// The list scrolls to the open chat only when it was opened from elsewhere (the keyboard, a card, "@chat"): a click
    /// on a row that is in view already leaves the list where it is.
    @State private var revealSelection = false
    /// The chat whose removal from a row's menu waits for a yes, and whether it goes in its app too.
    @State private var removingRow: (entry: ChatsEntry, thread: String)?
    @State private var removingRowInApp = false
    /// The chat closed with the back button while the tab shows one column: the list comes back scrolled to it.
    @State private var returnTo: String?
    /// The chats you opened or marked since the view, app or account last changed: they keep their place in a view they
    /// no longer match ("New" after reading one), so the rows under the pointer do not move up with every click.
    @State private var keptInView: Set<String> = []
    /// Brings the open chat into view in the list again, when it was asked for while open already.
    @State private var revealAgain = 0
    /// When the open chat was opened: a "Mark as unread" after that (in the other surface, on the iPhone) is not read
    /// again just because it is open here.
    @State private var openedAt = Date()
    /// The day the list is drawn for. Nothing else redraws the tab when a new day starts (overnight, or while the Mac
    /// slept), so without it a chat from yesterday stayed under "Today" with its time, until something else changed.
    @State private var day = ChatsDay.now()
    /// The day the list is drawn for, never behind the calendar: a day change the tab did not hear (it was not on
    /// screen, the Mac slept through it) still moves the groups and the rows' times on at the next redraw.
    private var today: Date { max(day, ChatsDay.now()) }
    /// The list is scrolling: a row the pointer rests on meanwhile fetches nothing (`ChatsRow`).
    @MainActor static var listScrolling = false
    /// The open chat: the one you opened last, also after the tab was closed or Nook restarted; nil shows none.
    @State private var selection: String? = ChatsTab.lastOpened
    /// The message the chat opened from search goes to (`ChatsFocus.message`).
    @State private var reveal: TranscriptReveal?
    /// A mail being written, in the pane where a conversation shows (`MailComposeView`); nil while none is.
    @State private var composing: MailDraft?
    /// A mail you started and left by opening a chat: New mail brings it back.
    @State private var parkedMail: MailDraft?
    /// One app's chats only (its source id), or all.
    @State private var filter: String? = ChatsTab.kept.filter
    /// Within the chosen app, one of its accounts only (by its name), while the app has chats in more than one.
    @State private var account: String? = ChatsTab.kept.account
    /// Within the chosen app, its chats, the status updates of its contacts or its channels (`ChatsListKind`).
    @State private var listKind: ChatsListKind = ChatsTab.kept.listKind
    /// Which chats the list shows by where they stand; the chat you opened stays while you read it.
    @AppStorage("nook.chats.view") private var view: ChatsView = .all
    /// Held without being observed by the tab (like `ChatReplyState`): typing only redraws the search field, and
    /// searching runs off the main thread over a pre-folded index before updating only the list rows.
    @State private var search = ChatsSearchController(initial: ChatsTab.kept.query)
    /// The groups folded shut (a click on their header); a search shows every group open.
    @State private var collapsed: Set<ChatsGroup> = ChatsTab.kept.collapsed
    @AppStorage("nook.chats.listWidth") private var listWidth = PanelLayout.chatsList
    /// How wide the sidebar is after you dragged its line, like every other line between panels; 0 follows the panel
    /// (a rail when it is narrow). A double-click on the line goes back to that. Remembered.
    @AppStorage("nook.chats.sidebarWidth") private var sidebarChoice: Double = 0
    @State private var sidebarDragStart: Double?
    /// The sidebar's width while its line is dragged (`PanelDrag`).
    @State private var liveSidebar: Double?
    private var sidebarSize: Double { liveSidebar ?? sidebarChoice }
    /// Settings › Chats: opening a chat reads it in Nook (`AppModel.readOpenedChat`). On by default; its app hears it only
    /// with "Also read in the app" on, which is off by default.
    @AppStorage(ChatsTab.readOnOpenKey) private var readOnOpen = true
    @State private var totalWidth: Double = 0
    @State private var entriesMemo = ChatsEntryMemo()
    @State private var shownMemo = ChatsShownMemo()
    @State private var countsMemo = ChatsCountsMemo()

    /// What the list was set to (search, app, account, kind of list, folded groups), kept while Nook runs so that a visit
    /// to another tab and back finds the list as it was left. Not kept across a restart.
    struct KeptList {
        var query = ""
        var filter: String?
        var account: String?
        var listKind: ChatsListKind = .chats
        var collapsed: Set<ChatsGroup> = []
    }
    static var kept = KeptList()

    static let readOnOpenKey = "nook.chats.readOnOpen"
    /// The apps Nook can link so that it writes in their chats: through its chat helper, or a bridge of its own.
    static let linkableApps = ChatHelper.apps.union(["teams", "snapchat", MailChatData.app])

    /// The chat you opened last, kept for the next time the tab opens.
    static var lastOpened: String? {
        get { UserDefaults.standard.string(forKey: "nook.chats.lastOpened").map(ChatIDMigration.current) }
        set { UserDefaults.standard.set(newValue, forKey: "nook.chats.lastOpened") }
    }

    /// Unread messages in every chat, for the dot on the tab.
    @MainActor
    static var unread: Int {
        ChatCaptureService.shared.visibleUnread
    }

    /// Set in the main window, where this tab's first column heads the sidebar (`PanelSidebarTop`).
    @Environment(\.panelSidebar) private var sidebarContext
    /// The sidebar folds to a rail of icons when the panel is narrow, so the list and the chat keep their room.
    /// Dragged narrower than `chatsSidebarFold`, it is the rail too.
    private var compactSidebar: Bool {
        // Heading the main window's sidebar, the column holds the traffic lights and Nook: a rail is too narrow for them.
        if sidebarContext != nil { return false }
        if sidebarSize > 0 { return sidebarSize < PanelLayout.chatsSidebarFold }
        return totalWidth > 0 && totalWidth < PanelLayout.chatsSidebarRoom
    }
    private var sidebarWidth: Double {
        if compactSidebar { return Double(PanelLayout.chatsRail) }
        // Heading the main window's sidebar, the column is never narrower than its head, or its rows would be pushed
        // against the window's left edge.
        let narrowest = sidebarContext == nil ? PanelLayout.chatsSidebarFold
            : max(PanelLayout.chatsSidebarFold, Double(PanelSidebarMetrics.headWidth))
        guard sidebarSize > 0 else { return max(Double(PanelLayout.chatsSidebar), narrowest) }
        // However wide you made it, the list keeps its narrowest width beside it.
        let room = totalWidth > 0 ? totalWidth - PanelLayout.minimumList - PanelSplit.handle : PanelLayout.chatsSidebarMax
        return max(narrowest, min(sidebarSize, PanelLayout.chatsSidebarMax, room))
    }
    /// Too narrow for the list and a chat side by side: one of them at a time (`PanelLayout.stacks`).
    private var stacked: Bool { PanelLayout.stacks(totalWidth - sidebarWidth) }

    var body: some View {
        Group {
            if inWindow {
                panelContent
                    .chatMediaStage(panelMediaStage)
            } else {
                panelContent
            }
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            if capture.status == .needsAccess { accessBar }
            if case .failed(let why) = capture.status { failedBar(why) }
            if all.isEmpty {
                empty
                // No list yet: the footer keeps the list's width at the bottom.
                if showsFooter { footer.frame(width: min(listWidth, max(totalWidth, PanelLayout.minimumList))) }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    // Too narrow for both (split view, a small window): the open chat over the whole width with a back
                    // button, else the sidebar and the list.
                    if !stacked || !detailShown {
                        sidebar
                        sidebarHandle
                        // The same split as the Agents tab: a list you can widen, a line, and the open chat beside it.
                        list
                            .padding(.leading, NookTheme.Spacing.md)
                            .listPanel(stacked: stacked, width: $listWidth, defaultWidth: PanelLayout.chatsList,
                                       available: max(totalWidth - sidebarWidth, 0),
                                       rest: PanelLayout.minimumConversation + PanelSplit.handle)
                    }
                    if !stacked || detailShown {
                        Group {
                            if composing != nil {
                                MailComposeView(draft: Binding(get: { composing ?? app.newMailDraft() },
                                                               set: { composing = $0 }),
                                                senders: app.mailSenders, onSend: sendComposed, onOpenInMail: openComposed,
                                                onClose: discardComposed)
                            } else if let current {
                                ChatsDetail(entry: current, capture: capture, readsWhileOpen: readsWhileOpen(current),
                                            reveal: reveal?.chat == current.id ? reveal : nil,
                                            onMarkUnread: { markUnread(current) }, onClose: closeChat,
                                            onBack: stacked ? closeChat : nil,
                                            onCompose: { draft in withAnimation(NookTheme.reveal) { composing = draft } })
                                    .equatable()
                                    .id(current.id)
                                    .transition(Self.paneTransition)
                            } else {
                                // No chat open (none picked yet, closed with Escape, or not in what the list shows).
                                VStack(spacing: NookTheme.Spacing.sm) {
                                    Image(icon: "bubble.left.and.bubble.right")
                                        .font(NookTheme.font(26, .light))
                                        .foregroundStyle(NookTheme.textMuted)
                                        .accessibilityHidden(true)
                                    Text(tr("chats.placeholder"))
                                        .font(NookTheme.TextStyle.body)
                                        .foregroundStyle(NookTheme.textSecondary)
                                    Text(tr("chats.placeholderDetail"))
                                        .font(NookTheme.TextStyle.detail)
                                        .foregroundStyle(NookTheme.textTertiary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(Self.paneTransition)
                            }
                        }
                        .padding(.leading, stacked ? 0 : NookTheme.Spacing.lg)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                // No animation over the row: one column at a time, it animated the whole list in and out with the
                // chat. The pane fades on its own (`paneTransition`).
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onLayoutWidthChange { totalWidth = $0 }
        .onAppear {
            takeFocus()
            ContactPhotos.shared.refresh()
            if !search.trimmedQuery.isEmpty { runSearch(immediate: true) }
        }
        .onDisappear { search.tabClosed() }
        // The pictures of the chats in the list whose app gives them on request, newest first, as their app shows them.
        // Again once a linked account's list of chats came in. Only once the switch to this tab has settled, as on Agents.
        .task(id: whatsApp.connected.map { "\($0.account) \($0.knownChats.count)" }.joined(separator: ",")) {
            try? await Task.sleep(for: NookTheme.tabSettle)
            guard !Task.isCancelled else { return }
            await app.loadChatAvatars(all)
        }
        // ⌘⇧[ and ⌘⇧] go to the chat above or below in the list, as they go through sessions on Agents.
        .keyCommands(["session.previous": { step(-1) }, "session.next": { step(1) }], enabled: !all.isEmpty)
        .confirmDelete($removingRow, question: { tr("confirm.deleteChat", $0.entry.name) },
                       detail: removingRowInApp
                           ? tr("chats.deleteInApp.detail", MessagingApps.app(id: removingRow?.entry.app ?? "")?.name ?? "")
                           : tr("confirm.deleteChat.detail"),
                       confirmTitle: removingRowInApp
                           ? tr("chats.deleteInApp", MessagingApps.app(id: removingRow?.entry.app ?? "")?.name ?? "")
                           : tr("chats.remove")) { pending in
            if selection == pending.entry.id { closeChat() }
            guard removingRowInApp, let route = app.chatRoute(for: pending.entry) else { return capture.remove(pending.thread) }
            Task { @MainActor in
                do {
                    try await app.deleteChatInApp(route: route, thread: pending.thread, name: pending.entry.name)
                } catch {
                    ToastCenter.shared.show(error.localizedDescription, kind: .error)
                }
            }
        }
        .onChange(of: viewModel.chatsFocus) { _, _ in takeFocus() }
        // Another app (or none) has accounts of its own: the account chosen before no longer applies.
        .onChange(of: filter) { _, value in
            account = nil
            keptInView = []
            ChatsTab.kept.filter = value
        }
        // Any change to the underlying chats or sidebar filters refreshes an active search off the main thread.
        .onChange(of: searchScope) { _, _ in
            if !search.trimmedQuery.isEmpty { runSearch(immediate: true) }
        }
        .onChange(of: collapsed) { _, value in ChatsTab.kept.collapsed = value }
        .onChange(of: view) { _, _ in keptInView = [] }
        // A new day: the groups ("Today", "Yesterday") and the rows' times move on with it.
        .onReceive(ChatsDay.changes) { _ in
            let now = ChatsDay.now()
            if now != day { day = now }
        }
        .onChange(of: account) { _, value in
            keptInView = []
            ChatsTab.kept.account = value
        }
        .onChange(of: listKind) { _, value in
            keptInView = []
            ChatsTab.kept.listKind = value
        }
        .onChange(of: selection) { old, id in
            // Opening a chat puts a mail being written aside; New mail brings it back.
            if id != nil, let draft = composing {
                parkedMail = Self.isBlank(draft) ? nil : draft
                composing = nil
            }
            ChatsTab.lastOpened = id
            openedAt = Date()
            if let old { keptInView.insert(old) }
        }
        // With "Read in Nook when opened" on, a chat you open is read in Nook, and so is what comes in while it is open:
        // its badge goes and stays gone after a restart. Its app hears it only where Nook can tell it and "Also read in
        // the app" (off by default) is on (`AppModel.readOpenedChat`). The same for every app.
        // Once the chat is on screen: reading it redraws the whole app (every badge), which in the frame it opens in made
        // the chat stall as it appeared.
        .task(id: current.map { "\($0.id) \($0.unread)" }) {
            try? await Task.sleep(for: NookTheme.tabSettle)
            guard !Task.isCancelled else { return }
            readOpenChat()
        }
        // The main window that opened behind the app you were in (at login) is read once you come to it.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in readOpenChat() }
        // A chat open in a tab that was out of sight (the notch closed, another tab or a sheet in front, the panel over
        // the window) when it was picked or when something new came in, is read once the tab comes into sight.
        .onChange(of: viewModel.isShowing(.inbox, inWindow: inWindow, ownWindow: ownWindow)) { _, showing in
            if showing { readOpenChat() }
        }
    }

    /// Whether what comes into the open chat is read in Nook a moment later (`readOpenChat`): the chat then shows it as
    /// read already, so a new message does not bring the "new" strip above the field for that moment and take it away again.
    private func readsWhileOpen(_ entry: ChatsEntry) -> Bool {
        guard readOnOpen, app.viewModel.isShowing(.inbox, inWindow: inWindow, ownWindow: ownWindow) else { return false }
        if let marked = capture.markedUnread(entry.id), marked > openedAt { return false }
        return true
    }

    /// Reads the open chat in Nook, only while you can be looking at this one: in the open notch, or in the main window
    /// while that is in front. A window that opened behind the app you are in leaves it unread.
    private func readOpenChat() {
        guard readOnOpen, app.viewModel.isShowing(.inbox, inWindow: inWindow, ownWindow: ownWindow), let entry = current,
              entry.read.isUnread || (entry.read == .readInNook && AppModel.readsInAppOnOpen) else { return }
        // Marked unread by hand while it was open here (from the notch, the main window, the iPhone): it stays so.
        if let marked = capture.markedUnread(entry.id), marked > openedAt { return }
        app.readOpenedChat(entry)
    }

    private var showsFooter: Bool { openOnAgents != nil && !app.demoMode }

    @ViewBuilder
    private var footer: some View {
        if let openOnAgents, showsFooter {
            PanelFooter(selected: "", open: openOnAgents, openSettings: { app.openSettings() }, history: app.history,
                        vertical: compactSidebar && !all.isEmpty)
        }
    }

    /// Opens the chat `offset` rows from the open one in the list (the first one when none is open). False at either end.
    private func step(_ offset: Int) -> Bool {
        let rows: [ChatsEntry]
        if let active = search.output.result {
            rows = active.entries
        } else {
            let days = ChatsGroup.Days()
            rows = shown.filter { !collapsed.contains(days.group(of: $0)) }
        }
        guard !rows.isEmpty else { return false }
        let index = selection.flatMap { id in rows.firstIndex { $0.id == id } }
        let next = index.map { $0 + offset } ?? (offset > 0 ? 0 : rows.count - 1)
        guard rows.indices.contains(next) else { return false }
        revealSelection = true
        selection = rows[next].id
        return true
    }

    /// Escape (see `ChatsDetail`): the open chat closes; the list stays.
    /// A conversation or a mail being written fills the pane beside the list.
    private var detailShown: Bool { current != nil || composing != nil }

    /// New mail: the one you put aside, else an empty one from the open mail chat's account.
    private func startMail() {
        withAnimation(NookTheme.reveal) {
            composing = parkedMail ?? app.newMailDraft(chatID: current?.chatID)
            parkedMail = nil
        }
    }

    private static func isBlank(_ draft: MailDraft) -> Bool {
        [draft.to, draft.cc, draft.subject, draft.body].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Sends the mail being written, after your click; it closes a moment after Mail took it.
    private func sendComposed() {
        guard let draft = composing else { return }
        composing?.state = .sending
        Task {
            do {
                try await app.sendNewMail(draft)
                guard composing?.id == draft.id else { return }
                composing?.state = .sent
                try? await Task.sleep(for: .seconds(1.2))
                if composing?.id == draft.id { withAnimation(NookTheme.reveal) { composing = nil } }
            } catch {
                if composing?.id == draft.id { composing?.state = .failed(error.localizedDescription) }
            }
        }
    }

    /// Hands the mail being written to Mail to finish there, and closes it here.
    private func openComposed() {
        guard let draft = composing else { return }
        Task {
            do {
                try await app.openNewMailInMail(draft)
                if composing?.id == draft.id { withAnimation(NookTheme.reveal) { composing = nil } }
            } catch {
                if composing?.id == draft.id { composing?.state = .failed(error.localizedDescription) }
            }
        }
    }

    private func discardComposed() {
        withAnimation(NookTheme.reveal) { composing = nil }
    }

    private func closeChat() {
        guard selection != nil else { return }
        if stacked { returnTo = selection }
        selection = nil
    }

    /// A chat (or the placeholder) fades in and the one before goes at once, as a tab does: only one chat is ever drawn,
    /// and nothing around the pane (the list, its rows) is animated with it. Opening, switching and closing alike.
    private static let paneTransition = AnyTransition.asymmetric(insertion: .opacity.animation(NookTheme.tabFade),
                                                                 removal: .identity)

    /// "Mark as unread", by hand: the badge comes back (and the app hears it where it takes it, `markChatUnread`), and an
    /// open chat closes so that opening it again reads it in Nook.
    private func markUnread(_ entry: ChatsEntry) {
        keptInView.insert(entry.id)
        if selection == entry.id {
            if stacked { returnTo = entry.id }
            selection = nil
        }
        app.markChatUnread(entry)
    }

    /// Shows what "@chat …" asked for.
    private func takeFocus() {
        guard let focus = viewModel.chatsFocus else { return }
        viewModel.chatsFocus = nil
        filter = focus.app
        account = nil
        view = .all
        search.input.text = focus.query
        ChatsTab.kept.query = focus.query
        let chat = focus.chat.map(ChatIDMigration.current)
        // A status update or a channel opens under its app's own tab: the list of every app shows chats only.
        if let chat, let apart = all.first(where: { $0.id == chat && $0.listKind != .chats }) {
            filter = apart.app
            listKind = apart.listKind
        } else {
            listKind = .chats
        }
        revealSelection = true
        // Already open: the selection does not change, so the list is asked to bring it into view itself.
        if chat != nil, chat == selection { revealAgain += 1 }
        selection = chat
        reveal = chat.flatMap { chat in focus.message.map { TranscriptReveal(chat: chat, message: $0) } }
        collapsed = []
        keptInView = []
        runSearch(immediate: true)
    }

    // MARK: The chats

    /// Every chat, newest first, as `ChatsEntry.all` lists them: made once per redraw (see `ChatsEntryMemo`).
    private var all: [ChatsEntry] { entriesMemo.entries(capture: capture) }

    /// The chats of the chosen app (or every app), and of its chosen account, before the view and the search narrow them.
    /// Status updates and channels only under the chosen app's own tabs, never in a list of chats.
    private var inApp: [ChatsEntry] {
        let kind = shownListKind
        guard let filter else { return all.filter { kind.shows($0) } }
        let chosen = shownAccount
        let chats = all.filter { $0.app == filter && (chosen == nil || $0.account == chosen) && kind.shows($0) }
        // One account chosen: its name on every row would only repeat the sidebar.
        guard chosen != nil else { return chats }
        return chats.map { var entry = $0; entry.showsAccount = false; return entry }
    }

    /// The lists the chosen app has here: its chats, and Status and Channels while it has status updates or channels.
    /// Only with more than one does its list get tabs.
    private var listKinds: [ChatsListKind] {
        guard let filter else { return [.chats] }
        let here = Set(all.lazy.filter { $0.app == filter }.map(\.listKind))
        return ChatsListKind.allCases.filter { $0 == .chats || here.contains($0) }
    }

    /// The list the chosen app shows: Status or Channels only while it has them, else its chats.
    private var shownListKind: ChatsListKind { listKinds.contains(listKind) ? listKind : .chats }

    /// The sidebar's app choice: picking another app (or all) opens on its chats again.
    private var appChoice: Binding<String?> {
        Binding(get: { filter }, set: { value in
            if value != filter { listKind = .chats }
            filter = value
        })
    }

    /// The accounts of the chosen app that have chats here, by name, while there is more than one; empty otherwise.
    /// The same for every app whose chats say which account they are in (WhatsApp with several phones linked).
    private var accounts: [String] {
        guard let filter else { return [] }
        let all = self.all
        return countsMemo.accounts(all: all, filter: filter) {
            let names = Set(all.lazy.filter { $0.app == filter }.compactMap(\.account))
            return names.count > 1 ? names.sorted { $0.localizedStandardCompare($1) == .orderedAscending } : []
        }
    }

    /// Your own picture in each of the chosen app's accounts, for their rows in the sidebar: WhatsApp gives it per linked
    /// phone; the other apps do not say who you are there with a picture, and keep the person mark.
    private var accountPictures: [String: String] {
        guard let filter, let link = MessagingApps.known(filter)?.ownLink else { return [:] }
        let picture: (String) -> String?
        switch link {
        case .whatsAppGateway: picture = { WhatsAppAccounts.shared.picture(ofAccount: $0) }
        }
        return Dictionary(accounts.compactMap { name in picture(name).map { (name, $0) } }) { a, _ in a }
    }

    /// The account the list narrows to: the chosen one, as long as the chosen app still has chats in it.
    private var shownAccount: String? { account.flatMap { accounts.contains($0) ? $0 : nil } }

    /// Chats with something new per account of the chosen app.
    private var newByAccount: [String: Int] { counts.newByAccount }

    private var counts: ChatsCountsMemo.Counts {
        countsMemo.counts(all: all, filter: filter, account: shownAccount, listKind: shownListKind) {
            ChatsCountsMemo.Counts(views: makeViewCounts(), newByApp: makeNewByApp(), newByAccount: makeNewByAccount(),
                                   newByKind: makeNewByKind())
        }
    }

    /// Chats with something new per account of the chosen app; status updates and channels count on their tab only.
    private func makeNewByAccount() -> [String: Int] {
        guard let filter else { return [:] }
        let fresh = all.filter { $0.app == filter && $0.read.isUnread && $0.listKind == .chats }
        return Dictionary(grouping: fresh.compactMap(\.account), by: { $0 }).mapValues(\.count)
    }

    private func makeNewByKind() -> [ChatsListKind: Int] {
        guard let filter else { return [:] }
        let chosen = shownAccount
        let fresh = all.filter {
            $0.app == filter && $0.listKind != .chats && $0.read.isUnread && (chosen == nil || $0.account == chosen)
        }
        return Dictionary(grouping: fresh, by: \.listKind).mapValues(\.count)
    }

    /// The chats that match the view and the app, in the list's order: group by group, newest first in each. A chat keeps
    /// its place when it is read, and the open one stays in the view while you read it, so nothing jumps.
    private var shown: [ChatsEntry] {
        shownMemo.shown(all: all, needle: "", view: view, filter: filter, account: shownAccount,
                        listKind: shownListKind, selection: selection, kept: keptInView, day: today) { makeShown() }
    }

    private func makeShown() -> [ChatsEntry] {
        let days = ChatsGroup.Days(now: today)
        let kept = inApp.filter { view.shows($0.read) || $0.id == selection || keptInView.contains($0.id) }
        return ChatsGroup.sorted(kept, needle: "", days: days)
    }

    /// The shown chats per group, in order; empty groups left out.
    private var sections: [ChatsSection] {
        _ = shown
        return shownMemo.sections
    }

    /// Everything that shapes search results outside the search text itself; any change refreshes an active search.
    private var searchScope: ChatsSearchController.Scope {
        _ = all
        return ChatsSearchController.Scope(
            entriesVersion: entriesMemo.version,
            inboxRevision: capture.inboxRevision,
            filter: filter,
            account: shownAccount,
            listKind: shownListKind,
            view: view,
            selection: selection,
            kept: keptInView,
            day: today
        )
    }

    private func runSearch(immediate: Bool) {
        let entries = all
        let scope = ChatsSearchController.Scope(
            entriesVersion: entriesMemo.version,
            inboxRevision: capture.inboxRevision,
            filter: filter,
            account: shownAccount,
            listKind: shownListKind,
            view: view,
            selection: selection,
            kept: keptInView,
            day: today
        )
        search.run(all: entries, threads: capture.inbox.threads, scope: scope, immediate: immediate)
    }

    /// The chat on the right: the one you opened, as long as the chosen app/account/tab holds it; none until you open
    /// one. Kept stable while searching so typing never tears down the open chat or steals focus from the search field.
    private var current: ChatsEntry? {
        guard let selection else { return nil }
        return inApp.first { $0.id == selection }
    }

    /// How many chats each view holds, in the chosen app.
    private var viewCounts: [ChatsView: Int] { counts.views }

    private func makeViewCounts() -> [ChatsView: Int] {
        var counts: [ChatsView: Int] = [:]
        for item in ChatsView.allCases { counts[item] = inApp.count(where: { item.shows($0.read) }) }
        return counts
    }

    /// Chats with something new, per app; status updates and channels count on the app's own tabs only.
    private var newByApp: [String: Int] { counts.newByApp }

    private func makeNewByApp() -> [String: Int] {
        Dictionary(grouping: all.filter { $0.read.isUnread && $0.listKind == .chats }, by: \.app).mapValues(\.count)
    }

    /// The apps that have chats here: the ones with something new first, then the busiest, and the one filtered on
    /// even when it has none yet. After them every source that is on and linked (you added it yourself, or Nook reads it
    /// with your login or link, as Instagram or Mail), also before it brought in a message. An app that is merely
    /// installed waits until it brings in a chat, so the sidebar shows what you linked, not every app on this Mac.
    private var apps: [String] {
        let all = self.all
        var result = countsMemo.apps(all: all) {
            let counts = Dictionary(grouping: all, by: \.app).mapValues(\.count)
            // From `all` itself, not `newByApp`: the memo is keyed on the chats alone.
            let fresh = Dictionary(grouping: all.filter { $0.read.isUnread }, by: \.app).mapValues(\.count)
            return counts.keys.sorted { a, b in
                let (fa, fb) = (fresh[a] ?? 0, fresh[b] ?? 0)
                if (fa > 0) != (fb > 0) { return fa > 0 }
                return counts[a]! != counts[b]! ? counts[a]! > counts[b]! : a < b
            }
        }
        if capture.enabled {
            for source in capture.sources.active
            where !result.contains(source.id) && Self.isLinked(source) {
                result.append(source.id)
            }
        }
        if let filter, !result.contains(filter) { result.append(filter) }
        return result
    }

    /// Whether a source is linked: one you added yourself, or a known app Settings › Chats shows as linked (a login, a
    /// phone link, Mail, the chat helper). The rest wait until they bring in a chat.
    @MainActor
    private static func isLinked(_ source: MessagingApp) -> Bool {
        if !MessagingApps.builtIn.contains(where: { $0.id == source.id }) { return true }
        return ChatAppStates.state(source.id, chats: 0)?.linked == true
    }

    /// The leftmost column: the views and apps, and under them the panel footer (settings, pull requests, usage, refresh),
    /// as wide as the sidebar, or one icon under the other in the rail.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            // In the main window the tabs and Search head this column, which runs along the window's left edge.
            // Leading, as the Agents list: anything wider than the column runs out on the right instead of the whole
            // column being centered on it and pushed against the window's left edge.
            PanelSidebarTop(compact: compactSidebar)
                .frame(width: sidebarWidth, alignment: .leading)
            ChatsSidebar(compact: compactSidebar, width: sidebarWidth, view: $view, app: appChoice, account: $account, counts: viewCounts, apps: apps,
                         newByApp: newByApp, accounts: accounts, newByAccount: newByAccount,
                         accountPictures: accountPictures,
                         addSource: { app.openConnections(.add(.chats)) })
            footer
                .frame(width: sidebarWidth, alignment: compactSidebar ? .center : .leading)
        }
        .padding(.trailing, compactSidebar ? NookTheme.Spacing.xs
                  : sidebarContext == nil ? NookTheme.Spacing.sm : SidePanelMetrics.sidebarGap)
        .panelSidebarColumn()
    }

    /// The line between the sidebar and the list, a drag line like every other one between panels: drag it to make the
    /// sidebar wider or narrower (narrow enough and it folds to the rail, wide enough and it opens again), double-click
    /// it to let the panel's width decide again.
    private var sidebarHandle: some View {
        EmbeddedSplitHandle(
            divider: true,
            help: "panel.resize",
            onDrag: { offset in
                let start = sidebarDragStart ?? sidebarWidth
                sidebarDragStart = start
                let dragged = start + offset
                PanelDrag.step($liveSidebar, to: dragged < PanelLayout.chatsSidebarFold
                    ? Double(PanelLayout.chatsRail) : min(dragged, PanelLayout.chatsSidebarMax))
            },
            onEnd: {
                sidebarDragStart = nil
                PanelDrag.commit($liveSidebar, to: $sidebarChoice)
            },
            onReset: { PanelDrag.still { sidebarChoice = 0 } }
        )
    }

    /// The list's title: the view, and the app when one is chosen ("New · Telegram"), and its account when one is
    /// ("New · WhatsApp · Business"), and Status or Channels under their tab, with the one action that fits it.
    private var listTitle: String {
        let appName = filter.map { MessagingApps.app(id: $0)?.name ?? $0 }
        let kind = shownListKind == .chats ? nil : shownListKind.title
        return [view.title, appName, shownAccount, kind].compactMap { $0 }.joined(separator: " · ")
    }

    private var listHeader: some View {
        // Whether anything is new from the memoized counts; the chats themselves only once the button is clicked.
        let hasNew: Bool
        if shownListKind != .chats {
            hasNew = (counts.newByKind[shownListKind] ?? 0) > 0
        } else if let filter {
            hasNew = (shownAccount.map { newByAccount[$0] ?? 0 } ?? newByApp[filter] ?? 0) > 0
        } else {
            hasNew = newByApp.values.contains { $0 > 0 }
        }
        return PanelListHeader(listTitle) {
            // A mail app's list writes new mail too, as a mail app does.
            if let filter, MailChatData.apps.contains(filter) {
                PanelNewButton(label: tr("chats.mail.new"), active: composing != nil) { startMail() }
            }
            if hasNew {
                ToolbarIconButton("checkmark.circle", tr("chats.markAllReadInNook")) {
                    app.markAllChatsReadInNook(inApp.filter { $0.read.isUnread })
                }
            }
        }
    }

    /// The chosen app's chats, the status updates of its contacts and its channels, as tabs: they never mix. Each tab
    /// says how many of its chats have something new, the same count the sidebar gives the app.
    private var kindTabs: some View {
        let newChats = shownAccount.map { newByAccount[$0] ?? 0 } ?? filter.flatMap { newByApp[$0] } ?? 0
        let items = listKinds.map { kind in
            NookTabBar<ChatsListKind>.Item(value: kind, title: kind.title,
                                           count: kind == .chats ? newChats : counts.newByKind[kind] ?? 0)
        }
        return NookTabBar(items: items, selected: shownListKind, onSelect: { kind in
            withAnimation(NookTheme.swap) { listKind = kind }
        }, segmented: true)
    }

    private var searchField: some View {
        Observing(search.input) {
            NookSearchField(
                prompt: tr("chats.search"),
                text: Binding(
                    get: { search.input.text },
                    set: { value in
                        search.input.text = value
                        ChatsTab.kept.query = value
                        runSearch(immediate: false)
                    }
                ),
                onSubmit: { runSearch(immediate: true) }
            )
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            listHeader
            if listKinds.count > 1 { kindTabs }
            searchField

            Observing(search.output) {
                let active = search.output.result
                let activeSections = active?.sections ?? sections
                let activeEntries = active?.entries ?? shown
                let isSearching = active != nil

                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        ChatsListRows(sections: activeSections, selected: current?.id, collapsed: collapsed, searching: isSearching,
                                      day: today, typing: typingLines,
                                      toggle: { group in
                                          if collapsed.contains(group) { collapsed.remove(group) } else { collapsed.insert(group) }
                                      },
                                      select: { id in
                                          revealSelection = false
                                          selection = id
                                      },
                                      rowAction: rowAction, menu: { entry in rowMenu(entry) })
                            .equatable()
                    }
                    // A chat opened from elsewhere (the keyboard, a card, search) is brought into view in the list. A click on a
                    // row does not move the list: scrolling a lazy list to a row it already shows could jump it to the top.
                    .onChange(of: selection) { _, id in
                        guard revealSelection else { return }
                        revealSelection = false
                        guard let id else { return }
                        // Once the list shows it (a folded group opens, a search ends) and the rows around it are laid out.
                        DispatchQueue.main.async { withAnimation(NookTheme.scroll) { proxy.scrollTo(id, anchor: .center) } }
                    }
                    .onChange(of: revealAgain) { _, _ in
                        guard revealSelection, let id = selection else { return }
                        revealSelection = false
                        DispatchQueue.main.async { withAnimation(NookTheme.scroll) { proxy.scrollTo(id, anchor: .center) } }
                    }
                    .onScrollPhaseChange { _, phase in ChatsTab.listScrolling = phase != .idle }
                    // Back from a chat while one column shows at a time: the list is where you left it, at that chat.
                    .onAppear {
                        guard let id = returnTo ?? (revealSelection ? selection : nil) else { return }
                        returnTo = nil
                        revealSelection = false
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                if activeEntries.isEmpty { emptyList(searching: isSearching) }
            }
            listHints
        }
    }

    /// What each chat someone types in shows in place of its newest message ("Jan is typing…"), by chat.
    private var typingLines: [String: String] {
        var lines: [String: String] = [:]
        for chat in typing.state.chats.keys {
            if let line = typing.line(chat) { lines[chat] = line }
        }
        return lines
    }

    /// The one step a row offers under the pointer: read what is new in Nook, pass a chat read in Nook on to its app,
    /// or make a chat that is read everywhere unread again.
    private func rowAction(_ entry: ChatsEntry) -> ChatsRowAction {
        let appName = MessagingApps.app(id: entry.app)?.name ?? entry.app
        switch entry.read {
        case .unread:
            return ChatsRowAction(to: .readInNook, title: tr("chats.row.markRead"), label: tr("chats.markReadInNook")) {
                keptInView.insert(entry.id)
                app.markChatReadInNook(entry)
            }
        case .readInNook:
            return ChatsRowAction(to: .read, title: tr("chats.row.markReadInApp", appName),
                                  label: tr("chats.markReadInApp", appName)) {
                keptInView.insert(entry.id)
                app.markChatReadInApp(entry)
            }
        case .read:
            return ChatsRowAction(to: .unread(1), title: tr("chats.row.markUnread"), label: tr("chats.markUnread")) {
                markUnread(entry)
            }
        }
    }

    /// Read and unread for a chat, the same in its row's menu and its "…" menu: what applies to where it stands.
    @ViewBuilder
    private func readMenu(_ entry: ChatsEntry) -> some View {
        let appName = MessagingApps.app(id: entry.app)?.name ?? entry.app
        if entry.read.isUnread {
            Button(tr("chats.markReadInNook")) { app.markChatReadInNook(entry) }
        }
        if entry.read != .read {
            Button(tr("chats.markReadInApp", appName)) { app.markChatReadInApp(entry) }
        }
        if !entry.read.isUnread {
            Button(tr("chats.markUnread")) { markUnread(entry) }
        }
    }

    /// A row's menu: read and unread, opening the chat's app, what that app lets Nook do with the chat, and removing it
    /// (after a yes). The open chat's "…" menu offers the same.
    @ViewBuilder
    private func rowMenu(_ entry: ChatsEntry) -> some View {
        let appName = MessagingApps.app(id: entry.app)?.name ?? entry.app
        readMenu(entry)
        Button(tr("chats.openApp", appName)) { app.openChatApp(entry.app) }
        ChatAppActions(entry: entry, app: app, run: { action in
            Task { @MainActor in
                do { try await action() } catch { ToastCenter.shared.show(error.localizedDescription, kind: .error) }
            }
        }, afterArchive: { if selection == entry.id { closeChat() } }) { thread, inApp in
            removingRowInApp = inApp
            removingRow = (entry, thread)
        }
    }

    /// The list is empty for what the sidebar chose: why, and one click to what there is.
    @ViewBuilder
    private func emptyList(searching: Bool) -> some View {
        if !searching, view != .all {
            VStack(spacing: NookTheme.Spacing.sm) {
                ListEmptyNote(tr("chats.view.empty." + view.rawValue))
                SmallGhostButton(title: tr("chats.unread.showAll")) { withAnimation(NookTheme.swap) { view = .all } }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, NookTheme.Spacing.xl)
        } else if !searching, let filter {
            // A source that is on but brought in nothing yet: why, and what to do about it.
            let name = MessagingApps.app(id: filter)?.name ?? filter
            VStack(spacing: NookTheme.Spacing.sm) {
                if let problem = capture.bridgeProblems[filter] {
                    InlineErrorText(problem, alignment: .center)
                } else if filter == capture.mailBridge.app {
                    mailEmpty
                } else if let bridge = capture.bridge(for: filter),
                          ![capture.messagesBridge.app, capture.whatsAppDesktopBridge.app].contains(bridge.app), !bridge.isReady {
                    // Slack, Telegram, Teams and the chat helper's apps keep their history elsewhere: connected once, Nook reads it from
                    // there.
                    ListEmptyNote(tr("chats.\(bridge.app).connectHint"))
                    SmallGhostButton(title: tr("chats.\(bridge.app).connect")) { app.openConnections(.chat(bridge.app)) }
                } else {
                    ListEmptyNote(tr("chats.source.empty", name))
                }
                SmallGhostButton(title: tr("chats.openApp", name)) { app.openChatApp(filter) }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, NookTheme.Spacing.xl)
        } else {
            ListEmptyNote(tr("chats.noMatch"))
                .frame(maxWidth: .infinity)
                .padding(.top, NookTheme.Spacing.xl)
        }
    }

    /// Mail with no chats yet: link it right here, or read it now while Mail is closed (Nook starts it out of sight), so a
    /// first batch of mail shows at once instead of waiting for a notification.
    @ViewBuilder
    private var mailEmpty: some View {
        let mail = capture.mailBridge
        if !mail.isLinked {
            ListEmptyNote(tr("chats.mail.connectHint"))
            SmallGhostButton(title: tr("chats.mail.link")) { capture.linkMail() }
        } else if !mail.isReady {
            ListEmptyNote(tr("chats.mail.closedHint"))
            SmallGhostButton(title: tr("chats.mail.readNow")) { capture.readMailNow() }
        } else {
            ListEmptyNote(tr("chats.mail.reading"))
        }
    }

    /// The quiet hints at the foot of the list, together in one place: what Nook waits for, and what one click adds.
    private var listHints: some View {
        ChatsListHints(waiting: capture.enabled && capture.status == .running && capture.inbox.threads.isEmpty,
                       enabled: capture.enabled, addMore: { app.openConnections(.add(.chats)) })
    }

    // MARK: Nothing yet

    @ViewBuilder
    private var empty: some View {
        if capture.enabled {
            WSEmptyState(symbol: "tray.full", title: tr("chats.waiting.title"), message: tr("chats.waiting.detail"))
        } else {
            WSEmptyState(symbol: "tray.full", title: tr("chats.empty.title"), message: tr("chats.empty.detail")) {
                // Every chat app is on by default: one click starts collecting, Settings is for choosing.
                NookPrimaryButton(title: tr("chats.empty.turnOn"), symbol: "tray.and.arrow.down") { turnOn() }
                NookGhostButton(title: tr("chats.empty.setup"), symbol: "gearshape") { app.openConnections(.add(.chats)) }
            }
        }
    }

    private func turnOn() {
        capture.enabled = true
        if let source = app.connectors.source(id: ChatInboxConnector.sourceID) { app.connectors.refresh(source) }
    }

    /// The notifications could not be read: why, and a way to try again.
    /// The same notice bar the panel shows under its tabs: why, in a line, with the one action that fixes it.
    private func failedBar(_ why: String) -> some View {
        PanelNoticeBar(title: tr("chats.status.failed"), detail: why, symbol: "exclamationmark.triangle.fill",
                       tone: NookTheme.coral, help: why) {
            NookNoticeActions(primary: NookNoticeAction(tr("chats.status.retry")) { capture.start() })
                .fixedSize()
        }
    }

    /// macOS keeps its notifications behind Full Disk Access.
    private var accessBar: some View {
        PanelNoticeBar(title: tr("chats.capture.needsAccess"), symbol: "lock.fill", tone: NookTheme.amber) {
            NookNoticeActions(primary: NookNoticeAction(tr("chats.capture.grant")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            })
            .fixedSize()
        }
    }
}

/// A group of the list: the chats you pinned on top, then by when a chat last moved, as every chat app has it. What is
/// new stands out in its row and under "New" in the sidebar, so reading a chat never moves it.
enum ChatsGroup: Int, Comparable, CaseIterable, Sendable {
    /// While you search: the chats whose own name (or one of whose people) holds the words, above every day.
    case named
    case pinned, today, yesterday, week, month, earlier

    static func < (lhs: ChatsGroup, rhs: ChatsGroup) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .named: return tr("chats.group.named")
        case .pinned: return tr("chats.group.pinned")
        case .today: return tr("chats.group.today")
        case .yesterday: return tr("chats.group.yesterday")
        case .week: return tr("chats.group.week")
        case .month: return tr("chats.group.month")
        case .earlier: return tr("chats.group.earlier")
        }
    }

    /// Where a chat goes: on top when you pinned it, else by its newest message.
    static func of(_ entry: ChatsEntry, now: Date, calendar: Calendar = .current) -> ChatsGroup {
        Days(now: now, calendar: calendar).group(of: entry)
    }

    /// The list in its order: group by group, newest first in each; while searching the chats found by their name
    /// come first, best match first (`ChatsEntry.rankedForSearch`).
    static func sorted(_ entries: [ChatsEntry], needle: String, days: Days = Days()) -> [ChatsEntry] {
        let named = needle.isEmpty ? [] : ChatsEntry.rankedForSearch(entries.filter { $0.nameRank(needle) != nil }, needle: needle)
        let ids = Set(named.map(\.id))
        let rest = entries.filter { !ids.contains($0.id) }
            .map { (entry: $0, group: days.group(of: $0)) }
            .sorted { a, b in
                if a.group != b.group { return a.group < b.group }
                return a.entry.last != b.entry.last ? a.entry.last > b.entry.last : a.entry.id < b.entry.id
            }
            .map(\.entry)
        return named + rest
    }

    /// Where each group starts, worked out once for a whole list: asking the calendar for every chat on every redraw
    /// of the list kept the main thread busy while you scrolled.
    struct Days {
        private let today: Date
        private let yesterday: Date
        private let week: Date
        private let month: Date

        init(now: Date = Date(), calendar: Calendar = .current) {
            today = calendar.startOfDay(for: now)
            yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            week = calendar.date(byAdding: .day, value: -7, to: today) ?? yesterday
            month = calendar.date(byAdding: .day, value: -30, to: today) ?? week
        }

        func group(of entry: ChatsEntry) -> ChatsGroup {
            if entry.pinned { return .pinned }
            if entry.last >= today { return .today }
            if entry.last >= yesterday { return .yesterday }
            if entry.last >= week { return .week }
            if entry.last >= month { return .month }
            return .earlier
        }

        /// The group a chat shows in while `needle` is searched: on top when its name answers it, else by its day.
        func group(of entry: ChatsEntry, searching needle: String) -> ChatsGroup {
            entry.nameRank(needle) != nil ? .named : group(of: entry)
        }
    }
}

/// The day the Chats list is drawn for, and when it may have moved on: the calendar day changed, the Mac woke (it may
/// have slept past midnight), or the clock or time zone changed.
enum ChatsDay {
    static func now(calendar: Calendar = .current) -> Date { calendar.startOfDay(for: Date()) }

    /// Made once: a publisher made again on every redraw would be subscribed to again each time.
    @MainActor static let changes: AnyPublisher<Void, Never> = {
        let center = NotificationCenter.default
        return Publishers.MergeMany(
            center.publisher(for: .NSCalendarDayChanged),
            center.publisher(for: .NSSystemClockDidChange),
            center.publisher(for: .NSSystemTimeZoneDidChange),
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
        )
        .map { _ in () }
        .receive(on: RunLoop.main)
        .eraseToAnyPublisher()
    }()
}

/// One group of the list and its chats, newest first.
struct ChatsSection: Identifiable, Equatable, Sendable {
    let group: ChatsGroup
    var entries: [ChatsEntry]
    var id: ChatsGroup { group }
}

/// A group's title above its chats, with how many there are; a click folds it shut or open.
struct ChatsGroupHeader: View {
    let title: String
    let count: Int
    let open: Bool
    /// The top group sits right under the filters; the others get room above.
    let first: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.xs) {
                // Written as a group's name everywhere else (no capitals, no tracking); the chevron says it folds.
                Text(title)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(hovering ? NookTheme.textSecondary : NookTheme.textTertiary)
                DisclosureChevron(open: open, size: 8)
                    .opacity(hovering || !open ? 1 : 0)
                Spacer(minLength: NookTheme.Spacing.xs)
                if !open {
                    Text("\(count)")
                        .font(NookTheme.TextStyle.caption)
                        .monospacedDigit()
                        .foregroundStyle(NookTheme.textTertiary)
                }
            }
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.top, first ? NookTheme.Spacing.xs : NookTheme.Spacing.lg)
            .padding(.bottom, NookTheme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.reveal, value: open)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(.isHeader)
    }
}

/// The one step a chat's row offers while the pointer is on it (see `ChatsTab.rowAction`).
struct ChatsRowAction {
    /// Where the chat stands after the click: the button shows that mark.
    let to: ChatReadState
    /// The short word on the button ("Read", "Read in WhatsApp", "Unread").
    let title: String
    /// The whole step, as the tooltip and VoiceOver say it.
    let label: String
    let perform: () -> Void
}

/// A chat in the list: its picture with its app's icon, its name, when, the newest message, and where it stands at the
/// end of that line: the count of what is new, one tick for read in Nook, two for read in the app too.
struct ChatsRow: View, Equatable {
    let entry: ChatsEntry
    let selected: Bool
    /// The day the list is drawn for (`ChatsDay`): a new day turns today's time into "Yesterday".
    var day = ChatsDay.now()
    /// Who types in this chat ("Jan is typing…"), in place of its newest message; nil while no one does.
    var typing: String? = nil
    /// What a click on the button that shows under the pointer does.
    var rowAction: ChatsRowAction? = nil
    let action: () -> Void
    @State private var hovering = false
    @State private var onActions = false
    /// What the pointer resting here fetches. The row asks `AppModel.shared` without observing it, so it does not redraw
    /// with every change of the app model.
    @State private var prefetch: Task<Void, Never>?
    /// A row is drawn again only when what it shows changed: the list redraws for much else (a bridge that read, the
    /// row under the pointer), and drawing every row again each time made scrolling stutter. The actions follow the
    /// entry, so an equal entry has the same ones.
    static func == (lhs: ChatsRow, rhs: ChatsRow) -> Bool {
        lhs.entry == rhs.entry && lhs.selected == rhs.selected && lhs.day == rhs.day && lhs.typing == rhs.typing
            && lhs.rowAction?.title == rhs.rowAction?.title
    }

    private var when: String {
        // A chat on the phone whose last message the gateway did not date.
        guard entry.last > .distantPast else { return "" }
        return NookDates.clockOrDay(entry.last)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // VoiceOver reaches the row itself, so the action is named there; the hover button would only repeat it.
            row.accessibilityAction(named: Text(rowAction?.label ?? "")) { rowAction?.perform() }
            // As the Nook and agent lists have it: the row's action where its time was, while the pointer is on it.
            // Made only then: a hidden button on every row (its tooltip, hover and pointer areas, its backdrop) was laid
            // out for each row that scrolled into view.
            if hovering, let rowAction {
                ChatMarkButton(to: rowAction.to, title: rowAction.title, help: rowAction.label, compact: true,
                               action: rowAction.perform)
                    .pointerStyle(.link)
                    // Only the button itself holds the card back, not the backdrop's fade or the padding around it.
                    .onHover { onActions = $0 }
                    .rowActionsBackdrop(NookTheme.rowFill(selected: selected, hovering: true, rest: .clear))
                    .padding(.top, NookTheme.Spacing.sm)
                    .padding(.trailing, NookTheme.Spacing.sm)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
        .hoverCard(suppressed: onActions, warm: true) {
            ChatsHoverCard(entry: entry)
        }
        // A row without a line under its name gets its newest message fetched.
        .onAppear { AppModel.shared.loadChatLine(entry) }
        .onHover { inside in
            // Rows sliding under a pointer that stands still while the list scrolls do not light up: each one made its
            // action button and ran the hover animation, frame after frame of the scroll.
            hovering = inside && !ChatsTab.listScrolling
            // What the click needs is fetched once the pointer rests on the chat, so it opens filled; passing over the
            // list on the way elsewhere fetches nothing.
            prefetch?.cancel()
            prefetch = nil
            // Rows sliding under a pointer that stands still while the list scrolls fetch nothing.
            if inside, !ChatsTab.listScrolling {
                let entry = self.entry
                prefetch = Task {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled, !ChatsTab.listScrolling else { return }
                    await AppModel.shared.prefetchChat(entry)
                }
            }
        }
        .animation(NookTheme.hover, value: hovering)
    }

    /// The newest message as the row shows it: after your own message's ticks without "You:", which the ticks say.
    private var previewText: String {
        let mine = tr("chat.you") + ": "
        guard entry.ticks != nil, entry.preview.hasPrefix(mine) else { return entry.preview }
        return String(entry.preview.dropFirst(mine.count))
    }

    /// Where the chat stands, in words, for VoiceOver.
    private var stateLabel: String {
        let state: String
        switch entry.read {
        case .unread(let count): state = tr("chats.status.unread", count)
        case .readInNook: state = tr("chats.legend.readInNook")
        case .read: state = tr("chats.legend.read")
        }
        return entry.muted ? state + ", " + tr("chats.row.muted") : state
    }

    private var row: some View {
        Button(action: action) {
            // The shared row (UI/Shared), the same as a chat's row on the iPhone.
            ChatListRowContent(
                name: entry.name, when: when,
                // A chat on the phone that wrote nothing since Nook was linked: its newest message is being fetched
                // (`loadChatLine`); until then the line stays blank rather than claiming something.
                preview: entry.preview.isEmpty ? " " : previewText,
                // Your own message drops "You:" for its ticks, so its icon comes first.
                previewSymbol: entry.previewSymbol,
                previewSender: entry.ticks != nil && entry.previewSender == tr("chat.you") ? nil : entry.previewSender,
                unread: entry.read.isUnread, muted: entry.muted, ticks: entry.ticks, typing: typing,
                // The account, while the list holds chats of more than one account of its app.
                detail: entry.showsAccount ? entry.account : nil, hidesTime: hovering && rowAction != nil
            ) {
                ChatsFace(entry: entry, size: SharedMetrics.avatar)
            } trailing: {
                // Where it stands, the same mark for every app; your own newest message has its ticks in front.
                if entry.showsReadMark { ChatReadMark(state: entry.read, muted: entry.muted) }
            }
            .roundedBackground(NookTheme.rowFill(selected: selected, hovering: hovering, rest: .clear), radius: NookTheme.Radius.card)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .accessibilityLabel("\([MessagingApps.app(id: entry.app)?.name ?? entry.app, entry.account].compactMap { $0 }.joined(separator: " "))"
                            + ", \(entry.name), \(stateLabel): \(entry.preview)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What a chat in the Chats tab shows on hover: its contact/group name, the app and account, group members,
/// the newest message, and when it last spoke.
private struct ChatsHoverCard: View {
    let entry: ChatsEntry

    private var appName: String {
        MessagingApps.app(id: entry.app)?.name ?? entry.app
    }

    private var sourceLine: String {
        let app = appName
        if let account = entry.account, !account.isEmpty {
            return "\(app) · \(account)"
        }
        return app
    }

    private var when: String {
        guard entry.last > .distantPast else { return "" }
        return NookDates.clockOrDay(entry.last)
    }

    var body: some View {
        HoverCard(title: entry.name) {
            HoverCardRow(symbol: "message", text: sourceLine)
            if let members = entry.members, !members.isEmpty {
                HoverCardRow(symbol: "person.2", text: members.joined(separator: ", "))
            }
            if let about = ChatProfile.text(entry.profile?.about) {
                HoverCardRow(symbol: "text.alignleft", text: about)
            }
            if !entry.preview.isEmpty {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(tr("chats.card.newest"))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                    Text(entry.preview)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textSecondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !when.isEmpty {
                HoverCardRow(symbol: "clock", text: when)
            }
            if entry.unread > 0 {
                HoverCardRow(symbol: "envelope.badge", text: tr("chats.status.unread", entry.unread))
            }
        }
    }
}

/// A chat's face in the list and over the open chat: its own picture from its app, else its photo in Contacts
/// (`ChatsAvatar`). It watches the pictures itself, so one decoded while you scroll redraws the faces only: when the tab
/// watched them, every picture that came in drew the whole tab again, sidebar and list, many times a second.
struct ChatsFace: View {
    let entry: ChatsEntry
    let size: CGFloat
    /// The chats' own pictures, decoded off the main thread as their rows come into view.
    @ObservedObject private var avatars = ChatAvatarImages.shared
    @ObservedObject private var photos = ContactPhotos.shared

    var body: some View {
        ChatsAvatar(name: entry.name, app: entry.app, photo: photo, size: size)
    }

    private var photo: NSImage? {
        // Straight to the image cache: a file check first cost a disk lookup per row on every redraw of the list. A
        // missing file gives no image either way.
        if let avatar = entry.avatar, let image = avatars.image(avatar, chat: entry.id) { return image }
        return photos.photo(handle: entry.handle, name: entry.name)
    }
}

/// Who a chat is with: their photo from Contacts, else their initials on a tint of their own (the same color their name
/// has in a group's bubbles), with the app the chat is in as a small badge on the corner. Search shows the same face on
/// a chat result.
struct ChatsAvatar: View {
    let name: String
    let app: String
    let photo: NSImage?
    let size: CGFloat

    var body: some View {
        face
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                SiteIcon(domain: nil, fallback: "bubble.left.fill", tint: NookTheme.textSecondary, size: size * 0.42, source: app)
                    .padding(NookTheme.Spacing.xxs / 2)
                    .background(Circle().fill(NookTheme.canvas))
                    .offset(x: NookTheme.Spacing.xs, y: NookTheme.Spacing.xxs)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var face: some View {
        if let photo {
            Image(nsImage: photo)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .clipShape(Circle())
        } else {
            ChatInitialsFace(name: name, initials: WAJID.initials(name), size: size)
        }
    }
}

/// The chat on the right: who and which app on top, the messages as bubbles, and how to answer below.
/// Pinning the chat on top of the list (in Nook, for every app), what its app lets Nook do with it (pin, mute, archive)
/// and removing it, after a yes: the same in a row's menu and in the open chat's "…" menu. Each group comes with its
/// divider, and nothing of the app's own shows where the app allows none.
private struct ChatAppActions: View {
    let entry: ChatsEntry
    let app: AppModel
    /// Runs a change in the chat's app; the caller shows a failure.
    let run: (@escaping () async throws -> Void) -> Void
    /// The chat is archived or deleted in its app: the caller closes it if it is open.
    let afterArchive: () -> Void
    /// Removing waits for a yes: the chat's id, and whether it goes in its app too (else from Nook only).
    let remove: (String, Bool) -> Void

    var body: some View {
        let appName = MessagingApps.app(id: entry.app)?.name ?? entry.app
        let route = app.chatRoute(for: entry)
        let abilities = app.chatAbilities(route)
        // Pinning on top of Nook's own list works for every app, also one that lets no other app pin a chat.
        Divider()
        Button(tr(entry.pinned ? "chats.unpin" : "chats.pin")) { ChatPins.shared.toggle(entry.id) }
        if let route, abilities.pin || abilities.mute || abilities.archive {
            Divider()
            if abilities.pin {
                Button(tr(abilities.pinned ? "chats.unpinInApp" : "chats.pinInApp", appName)) {
                    run { try await app.setChatPinned(!abilities.pinned, route: route, name: entry.name) }
                }
            }
            if abilities.mute {
                Button(tr(abilities.muted ? "chats.unmuteInApp" : "chats.muteInApp", appName)) {
                    run { try await app.setChatMuted(!abilities.muted, route: route, name: entry.name) }
                }
            }
            if abilities.archive {
                Button(tr("chats.archiveInApp", appName)) {
                    run {
                        try await app.archiveChat(route: route, thread: app.chatThread(entry), name: entry.name)
                        afterArchive()
                    }
                }
            }
        }
        if let thread = app.chatThread(entry) {
            Divider()
            Button(tr("chats.remove"), role: .destructive) { remove(thread, false) }
            if route != nil, abilities.deleteChat {
                Button(tr("chats.deleteInApp", appName), role: .destructive) { remove(thread, true) }
            }
        }
    }
}

/// What you are typing to a chat (`ChatsDetail`), held without being observed by the chat: only its field watches it.
/// Each change is kept as the chat's draft (`ComposerDraftStore` writes it out a moment later), except while the field
/// changes one of your messages (`draftKey` is nil then).
@MainActor
final class ChatReplyState: ObservableObject {
    /// The key of the chat's draft; nil while the field holds a message of yours being changed.
    var draftKey: String?
    @Published var text = "" {
        didSet {
            guard text != oldValue, let draftKey else { return }
            ComposerDraftStore.shared.save(sessionID: draftKey, text: text)
        }
    }

    init(draftKey: String?) {
        self.draftKey = draftKey
    }
}

private struct ChatsDetail: View, Equatable {
    let entry: ChatsEntry
    @ObservedObject var capture: ChatCaptureService
    /// The tab reads what comes in here in a moment (`ChatsTab.readsWhileOpen`): the chat shows it read already.
    var readsWhileOpen = false
    /// What a linked WhatsApp account can do now (edit, pin, vote…) is part of what this chat offers.
    @ObservedObject private var whatsApp = WhatsAppAccounts.shared
    /// "Mark as unread" in the header: the tab closes the chat and shows its badge again.
    var onMarkUnread: () -> Void = {}
    /// Escape: the tab closes the chat.
    var onClose: () -> Void = {}
    /// Back to the list, while the tab shows one column at a time; nil while the list sits beside the chat.
    var onBack: (() -> Void)? = nil
    /// A mail chat's answer to everyone or forward: the tab writes it in the pane (`MailComposeView`).
    var onCompose: (MailDraft) -> Void = { _ in }
    /// The message the chat opens on (a search hit in it); its older messages are fetched first when it is not in yet.
    var reveal: TranscriptReveal? = nil
    /// `reveal` once its message is in the chat: what the transcript goes to.
    @State private var revealing: TranscriptReveal?
    /// How many messages were new as the chat opened, for the mail view to open them.
    private let newWhenOpened: Int
    /// Asked, not watched, as in the tab: each change of the app model (four a second while an agent works) built the
    /// chat's header and answer field again. What the chat can do follows the chat services it watches.
    private var app: AppModel { AppModel.shared }
    /// What you type, held without being observed (as `NookComposerState`): as state of this view every key drew the
    /// whole chat again (its header, its messages, what Nook can do here). Only the field watches it (`Observing`).
    @State private var replyState: ChatReplyState
    private var reply: String {
        get { replyState.text }
        nonmutating set { replyState.text = newValue }
    }
    @State private var notice: String?
    /// The sends still going to the chat, one after another: each waits for the one before it, so messages arrive in
    /// the order you sent them while the field is free for the next one at once.
    @State private var sending: Task<Void, Never>?
    @FocusState private var replyFocused: Bool
    /// Where a photo goes big (`ImageModal`), and a video in the main window.
    @Environment(\.chatMediaStage) private var mediaStage
    /// The message the field answers, quoted above it until it is sent or let go.
    @State private var replyingTo: ChatBubble?
    /// Your message whose text the field changes, shown above it until the change goes or is let go. Its text in the
    /// field is not an unsent answer: while it is set, what the field holds is not kept as the chat's draft.
    @State private var editingState: ChatBubble?
    private var editing: ChatBubble? {
        get { editingState }
        nonmutating set {
            editingState = newValue
            replyState.draftKey = newValue == nil ? Self.draftKey(entry.id) : nil
        }
    }
    /// The message whose deletion waits for your choice: for you, or for everyone.
    /// The messages a delete was asked for: one, or an album's pictures together.
    @State private var deleting: [ChatBubble]?
    /// Messages you deleted for yourself, which this chat no longer shows.
    @ObservedObject private var hiddenMessages = ChatHiddenMessages.shared
    @State private var bubblesMemo: ChatBubblesMemo
    /// What you sent that its app has not shown back yet: it is in the chat at once.
    @ObservedObject private var outbox = ChatOutbox.shared
    /// Who is typing in this chat, under its last message.
    @ObservedObject private var typing = ChatTypingCenter.shared
    /// The collected chat whose removal waits for a yes, and whether it goes in its app too (else from Nook only).
    @State private var removing: String?
    @State private var removingInApp = false
    /// The chat's info (`ChatsInfoSheet`), open over its header.
    @State private var infoOpen = false
    @State private var nameHovering = false
    /// The message being forwarded and the chats it can go to, while the picker is open over the chat.
    @State private var forwarding: (bubbles: [ChatBubble], forwards: [ChatForward], targets: [ChatForwardPicker.Target])?
    /// The chats Nook writes in through the linked chat service, for what can be done in this one.
    @ObservedObject private var linked = ChatCaptureService.shared.serviceBridge
    /// Files waiting to go, the poll, place, contact or sticker panel, and the voice recorder.
    @StateObject private var composer = ChatComposerModel()
    /// How many messages were new when the chat opened (before opening read them), and the first of them once the chat
    /// shows them: the transcript draws "New messages" above it.
    @State private var unreadAtOpen: Int
    @State private var newFrom: String?

    init(entry: ChatsEntry, capture: ChatCaptureService, readsWhileOpen: Bool = false, reveal: TranscriptReveal? = nil,
         onMarkUnread: @escaping () -> Void = {}, onClose: @escaping () -> Void = {}, onBack: (() -> Void)? = nil,
         onCompose: @escaping (MailDraft) -> Void = { _ in }) {
        self.entry = entry
        self.readsWhileOpen = readsWhileOpen
        self.reveal = reveal
        self.onCompose = onCompose
        self.newWhenOpened = entry.unread
        self.capture = capture
        self.onMarkUnread = onMarkUnread
        self.onClose = onClose
        self.onBack = onBack
        _unreadAtOpen = State(initialValue: entry.unread)
        _bubblesMemo = State(initialValue: ChatBubblesMemo.kept(for: entry.id))
        _replyState = State(initialValue: ChatReplyState(draftKey: Self.draftKey(entry.id)))
    }

    /// The open chat is drawn again for its own changes (what it observes) and when it shows another state of its chat;
    /// a redraw of the tab around it (the list scrolling, a picture in a row, a typing line in another chat) leaves it
    /// alone. The closures do the same for the same chat.
    static func == (lhs: ChatsDetail, rhs: ChatsDetail) -> Bool {
        lhs.entry == rhs.entry && (lhs.onBack == nil) == (rhs.onBack == nil) && lhs.readsWhileOpen == rhs.readsWhileOpen
            && lhs.reveal == rhs.reveal
    }

    /// Where the chat stands as it shows here: what is about to be read in Nook (`readsWhileOpen`) shows as read in Nook,
    /// so the strip above the field and the mark in the header stay put while a message comes in.
    private var shownRead: ChatReadState {
        readsWhileOpen && entry.read.isUnread ? .readInNook : entry.read
    }

    /// Places "New messages" above the first of what was new, once the chat shows it.
    private func landNew() {
        guard newFrom == nil, unreadAtOpen > 0 else { return }
        let incoming = bubbles.filter { !$0.fromMe }
        guard incoming.count >= unreadAtOpen else { return }
        newFrom = incoming[incoming.count - unreadAtOpen].id
        unreadAtOpen = 0
    }

    /// The key of a chat's unsent answer in `ComposerDraftStore`.
    private static func draftKey(_ chatID: String) -> String { "chat:" + chatID }

    /// What you were typing to a chat, also under the id it had before WhatsApp joined the shared inbox.
    private static func draft(_ chatID: String) -> String? {
        ComposerDraftStore.shared.draft(for: draftKey(chatID))
            ?? ChatIDMigration.previous(chatID).flatMap { ComposerDraftStore.shared.draft(for: draftKey($0)) }
    }

    private var appName: String { MessagingApps.app(id: entry.app)?.name ?? entry.app }

    /// The app as the header names it, with the WhatsApp account while more than one is linked ("WhatsApp · Business").
    private var appLine: String { entry.account.map { appName + " · " + $0 } ?? appName }

    /// Where what you send goes: WhatsApp, Telegram or Nook's chat helper; nil copies the text for the chat's own app.
    private var route: ChatRoute? { app.chatRoute(for: entry) }

    /// The apps whose "Nook can only read this" line you put away, by id, comma-separated.
    @AppStorage("nook.chats.limitsHidden") private var limitsHidden = ""

    /// A chat Nook can only read says so above its field, with the step that lets Nook write in it; nil where Nook writes.
    private func limitsLine(route: ChatRoute?) -> AnyView? {
        guard route == nil, !limitsHidden.split(separator: ",").contains(Substring(entry.app)) else { return nil }
        let id = entry.app
        return AnyView(ChatLimitsLine(appName: appName, linkable: ChatsTab.linkableApps.contains(id),
                                      link: { app.openConnections(.chat(id)) },
                                      openApp: { app.openChatApp(id) },
                                      dismiss: { withAnimation(NookTheme.reveal) { limitsHidden += (limitsHidden.isEmpty ? "" : ",") + id } }))
    }

    /// What Nook can do in this chat, the same list for every app.
    private var abilities: ChatAbilities { app.chatAbilities(route) }

    /// The stickers and GIFs in this chat, newest first, for the sticker panel.
    private func shelfItems(_ bubbles: [ChatBubble]) -> [ChatShelfItem] {
        bubbles.reversed().compactMap { bubble in
            switch bubble.media {
            case .sticker(let url): return ChatShelfItem(url: url, gif: false)
            case .gif(let url): return ChatShelfItem(url: url, gif: true)
            default: return nil
            }
        }
    }

    private var bubbles: [ChatBubble] {
        let all = bubblesMemo.bubbles(capture.inbox.threads[entry.id]) { thread in
            thread.map { ChatBubble.bubbles($0) { NookDates.clock($0) } } ?? []
        }
        return outbox.bubbles(hiddenMessages.visible(all, in: entry.id) { $0.id }, chat: entry.id)
    }

    /// "For everyone" is offered for your own message in an app that takes it; "for me" for every message.
    /// Past the app's time for it (WhatsApp two days, Signal a day) only "for me" is left.
    private func canDeleteForEveryone(_ bubble: ChatBubble) -> Bool {
        bubble.fromMe && !bubble.deleted && abilities.canDelete(sentAt: bubble.date) && route != nil
    }

    /// A mail app's conversation as mail (`MailThreadView`): every mail whole, read from Mail as it opens.
    private var mailThread: some View {
        let thread = capture.inbox.threads[entry.id]
        let messages = hiddenMessages.visible(thread?.messages ?? [], in: entry.id) { $0.id }
        let mail = capture.mailBridge
        let load: ((String) async throws -> MailChatData.Message)? = entry.app == mail.app ? { try await mail.message($0) } : nil
        return MailThreadView(messages: messages, contact: entry.name, account: thread?.account, unread: newWhenOpened,
                              load: load) { action, message, whole in
            mailAction(action, message, whole)
        }
    }

    /// Answer goes to the field under the conversation, where Nook answers through Mail; everything else in the pane or
    /// in Mail. A chat Nook cannot answer in (a mail app it knows by its notifications) answers in a new mail.
    private func mailAction(_ action: MailThreadAction, _ message: InboxMessage, _ whole: MailChatData.Message?) {
        switch action {
        case .reply where route != nil:
            replyFocused = true
        case .reply, .replyAll, .forward:
            var draft = app.mailDraft(action == .forward ? .forward : .replyAll, for: message, whole: whole,
                                      contact: entry.name, chatID: entry.chatID)
            if action == .reply, let first = draft.to.components(separatedBy: ",").first {
                draft.to = first.trimmingCharacters(in: .whitespaces)
                draft.cc = ""
            }
            onCompose(draft)
        case .openInMail:
            app.openMailMessage(whole, app: entry.app)
        }
    }

    /// What the choice says each way does, in this chat's app.
    private func deleteDetail(_ bubbles: [ChatBubble]) -> String {
        var forMe: String
        forMe = abilities.deleteForMe ? tr("chat.delete.forMe.app", appName) : tr("chat.delete.forMe.local", appName)
        if bubbles.allSatisfy(canDeleteForEveryone) { forMe += "\n\n" + tr("chat.delete.forEveryone.detail", appName) }
        if bubbles.count > 1 { forMe = tr("chat.album.deleteCount", bubbles.count) + "\n\n" + forMe }
        return forMe
    }

    var body: some View {
        // Made once per redraw: each read filters the hidden messages and lays the outbox over them again.
        let bubbles = self.bubbles
        VStack(alignment: .leading, spacing: 0) {
            header(hasMessages: !bubbles.isEmpty)
                .padding(.bottom, NookTheme.Spacing.md)
            NookDivider()
            // The messages and the field take the whole width, as a chat app's do: theirs on the left edge, yours on the
            // right. Each bubble stays narrow enough to read (`ChatBubbleView.maxWidth`), however wide the window is.
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if bubbles.isEmpty { emptyChat }
                    if MailChatData.apps.contains(entry.app) {
                        mailThread
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // As the chat transcript: the messages stay under the header, not over it.
                            .clipped()
                    } else {
                        ChatTranscript(bubbles: bubbles, contact: entry.name, fills: true,
                                       onOpen: { open($0) }, onZoom: { zoom($0) },
                                       onReply: abilities.reply ? quote : nil,
                                       onReact: abilities.react ? react : nil,
                                       onEdit: abilities.edit ? edit : nil, editFor: abilities.editFor,
                                       onDelete: { deleting = $0 },
                                       onForward: startForward,
                                       onVote: canVote ? vote : nil, onLoadOlder: canLoadOlder ? loadOlder : nil,
                                       onVersions: { [entry] bubble in
                                           await ChatCaptureService.shared.versions(chat: entry.id, message: bubble.id)
                                       },
                                       typing: typing.line(entry.id),
                                       typingFace: ChatTypingFace.first(typing.typists(entry.id),
                                                                        in: capture.inbox.threads[entry.id]),
                                       newFrom: newFrom, reveal: revealing)
                            .equatable()
                            .environment(\.chatFetchFile, ChatFileFetch(chat: entry.id) { [entry] in await app.fetchChatFile($0, in: entry) })
                            .padding(.horizontal, NookTheme.Spacing.xs)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                // What waits to go shows big, over the chat; the field below stays, for the words that go with it.
                .overlay {
                    if composer.hasFiles {
                        ChatAttachmentReview(model: composer, edits: composer.edits, sends: app.chatSends(route)) {
                            replyFocused = true
                        }
                        .transition(.opacity)
                    }
                }
                .animation(NookTheme.reveal, value: composer.hasFiles)
                // Drawn again for each key you type, without the chat around it.
                Observing(replyState) { footer(bubbles: bubbles) }
                    .padding(.top, NookTheme.Spacing.sm)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay {
            if let forwarding {
                ChatForwardPicker(quote: forwardQuote(forwarding.bubbles), targets: forwarding.targets,
                                  onCancel: { withAnimation(NookTheme.reveal) { self.forwarding = nil } },
                                  onForward: { forward(forwarding.forwards, to: $0) })
                    .transition(.opacity)
            }
        }
        // Deleting asks how: for you (every app; it leaves Nook on this Mac, and Telegram for you), or for everyone (your
        // own message, in an app that takes it).
        .confirmationDialog(tr("chat.delete.choose"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { bubbles in
            if bubbles.allSatisfy(canDeleteForEveryone) {
                Button(tr("chat.delete"), role: .destructive) { delete(bubbles) }
            }
            Button(tr("chat.delete.forMe"), role: .destructive) {
                withAnimation(NookTheme.reveal) {
                    for bubble in bubbles {
                        app.deleteInChatForMe(bubble, route: route, chat: entry.id, name: entry.name)
                    }
                }
            }
            Button(tr("button.cancel"), role: .cancel) {}
        } message: { bubbles in
            Text(deleteDetail(bubbles))
        }
        // Opened on a message (a search hit): older messages come in, a page at a time, until it is there, the same for
        // every app; then the transcript goes to it.
        .task(id: reveal) {
            guard let reveal, reveal.chat == entry.id else { return }
            var pages = 0
            while !Task.isCancelled, capture.inbox.threads[entry.id]?.messages.contains(where: { $0.id == reveal.message }) == false,
                  canLoadOlder, pages < Self.revealPages {
                pages += 1
                guard await loadOlder() else { break }
            }
            guard !Task.isCancelled else { return }
            revealing = reveal
        }
        .task(id: entry.id) {
            // Every app the same: an opened chat is read from its app, so it shows the newest messages. Once it is on
            // screen: what comes back redraws the chat, which in the frame it opens in made it stall as it appeared.
            landNew()
            try? await Task.sleep(for: NookTheme.tabSettle)
            guard !Task.isCancelled else { return }
            await app.openedChat(entry)
            landNew()
        }
        // While a chat is open Nook is online in it where its app needs that to say who types (WhatsApp).
        .onAppear {
            app.setChatOnline(entry)
            // The pictures of its newest messages, a few at a time, unless hovering it in the list started that already.
            ChatMediaWarmup.warm(capture.inbox.threads[entry.id])
        }
        .onDisappear { app.setChatOnline(nil) }
        // Nothing waiting for one chat goes to the next.
        .onChange(of: entry.id) { _, id in
            app.setChatOnline(entry)
            composer.reset()
            editing = nil
            // The field's draft key follows the chat before its text does, so one chat's draft is never kept as another's.
            replyState.draftKey = Self.draftKey(id)
            reply = Self.draft(id) ?? ""
            replyFocused = true
        }
        // What you were typing to this chat stays when the notch closes, and comes back when you open the chat again.
        // An opened chat puts the cursor in the field, after a brief wait for the panel to take the keyboard.
        .onAppear {
            if reply.isEmpty, let saved = Self.draft(entry.id) { reply = saved }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { replyFocused = true }
        }
        // The panel can take the keyboard after the chat appeared: the field asks again.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard note.object is NotchPanel, !replyFocused, mediaStage?.isShowing != true, composer.panel == nil else { return }
            replyFocused = true
        }
        // A file or picture dropped on the chat waits above the field, as one chosen with "+".
        .composerDrop(of: [.fileURL, .image], $composer.drop) { providers in
            !app.chatSends(route).isEmpty && composer.accept(providers)
        }
        // Escape, also when nothing in the chat has the keyboard (a row in the list was clicked last).
        .onEscapeKey(perform: escape)
    }

    /// Escape first shrinks an enlarged photo back, closes a poll, place, contact or sticker panel, leaves the tool in
    /// use on a waiting picture and then the preview of what waits, and lets go of a message being changed or quoted;
    /// only then does it close the chat.
    private func escape() {
        if let mediaStage, mediaStage.isShowing {
            mediaStage.close()
        } else if forwarding != nil {
            withAnimation(NookTheme.reveal) { forwarding = nil }
        } else if composer.panel != nil {
            composer.closePanel()
        } else if composer.edits.tool != nil {
            composer.edits.tool = nil
        } else if composer.hasFiles {
            withAnimation(NookTheme.reveal) { composer.discardFiles() }
        } else if editing != nil {
            withAnimation(NookTheme.reveal) { editing = nil }
            reply = ""
        } else if replyingTo != nil {
            withAnimation(NookTheme.reveal) { replyingTo = nil }
        } else {
            onClose()
        }
    }

    /// A photo enlarges inside Nook (`ImageModal`), over the window or the notch's panel; a photo Nook does not have yet
    /// opens as any file does.
    private func zoom(_ bubble: ChatBubble) {
        guard let mediaStage, case .photo(let url) = bubble.media,
              let image = bubble.image ?? ChatMediaImages.image(url) else { return open(bubble) }
        mediaStage.show(photo: url, preview: image, name: bubble.attachment ?? "", open: { open(bubble) })
    }

    /// Whether a poll in this chat can be voted on from here, as its app allows (`ChatAbilities.vote`).
    private var canVote: Bool { abilities.vote }

    /// Your vote on a poll, after your own click; when it cannot go, the chat says so and the poll shows the old count.
    private func vote(_ bubble: ChatBubble, _ choice: [String]) {
        guard let route else { return }
        Task { @MainActor in
            do {
                try await app.voteInChat(choice, on: bubble, route: route, name: entry.name)
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    /// The field answers this message: it shows above the field until the answer goes.
    /// Opens the forward picker for a message: every chat Nook can write in, of every app, each marked by whether it
    /// takes the message's file. A file Nook does not have on this Mac cannot go, so its message is not forwarded half.
    private func startForward(_ bubbles: [ChatBubble]) {
        var forwards: [ChatForward] = []
        for bubble in bubbles {
            let (file, kind): (URL?, ChatMedia.Kind?) = {
                switch bubble.media {
                case .photo(let url): return (url, .photo)
                case .video(let url): return (url, .video)
                case .gif(let url): return (url, .gif)
                case .sticker(let url): return (url, .sticker)
                case .audio(let url, _): return (url, .audio)
                case .file, .photoComing: return (bubble.attachment == nil ? nil : bubble.file, nil)
                }
            }()
            // A picture Nook does not have on this Mac cannot go: nothing is forwarded half.
            guard bubble.attachment == nil || file != nil,
                  let forward = ChatForward(text: bubble.text, file: file, kind: kind) else {
                ToastCenter.shared.warning(tr("chat.forward.notHere"))
                return
            }
            forwards.append(forward)
        }
        guard !forwards.isEmpty else { return }
        let targets = ChatsEntry.all(capture: capture).compactMap { target -> ChatForwardPicker.Target? in
            guard let route = app.chatRoute(for: target) else { return nil }
            let sends = app.chatSends(route)
            // A chat takes the album when it takes each picture of it; the first that changes form says how.
            return ChatForwardPicker.Target(entry: target, fits: forwards.allSatisfy { $0.fits(sends) },
                                            goesAs: forwards.lazy.compactMap { $0.goesAs(sends) }.first)
        }
        withAnimation(NookTheme.reveal) { forwarding = (bubbles, forwards, targets) }
    }

    /// What the forward picker quotes: the message, or for an album the first picture's sender with "N photos and videos".
    private func forwardQuote(_ bubbles: [ChatBubble]) -> BubbleQuote {
        var quote = bubbles[0].quote(contact: entry.name)
        if bubbles.count > 1 { quote.text = String(format: tr("chat.album.label"), bubbles.count) }
        return quote
    }

    /// Sends the messages to each chosen chat in turn, after your click on Forward; a toast says how it went.
    private func forward(_ forwards: [ChatForward], to targets: [ChatsEntry]) {
        withAnimation(NookTheme.reveal) { forwarding = nil }
        enqueue {
            var failed: [String] = []
            var lastError: Error?
            for target in targets {
                do {
                    for forward in forwards { try await app.forwardChatMessage(forward, to: target) }
                } catch {
                    failed.append(target.name)
                    lastError = error
                }
            }
            if let lastError {
                ToastCenter.shared.error(lastError, title: tr("chat.forward.failed", failed.joined(separator: ", ")))
            } else {
                ToastCenter.shared.success(targets.count == 1 ? tr("chat.forward.done", targets[0].name)
                                                              : tr("chat.forward.doneMany", targets.count))
            }
        }
    }

    private func quote(_ bubble: ChatBubble) {
        withAnimation(NookTheme.reveal) { replyingTo = bubble }
        replyFocused = true
    }

    /// Your emoji on a message, after your own click (the same one again takes it back); the chat shows it at once.
    private func react(_ bubble: ChatBubble, _ emoji: String) {
        guard let route else { return }
        let thread = app.chatThread(entry)
        Task { @MainActor in
            do {
                try await app.reactInChat(emoji, to: bubble, route: route, thread: thread, name: entry.name)
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    /// The field takes your message's text to change it; Return sends the change instead of a new message.
    private func edit(_ bubble: ChatBubble) {
        // Past the app's time to change it (WhatsApp 15 minutes, Signal a day) the field would only be refused later.
        guard abilities.canEdit(sentAt: bubble.date) else {
            notice = ChatAction.Refusal.tooOld.message(app: appName, abilities: abilities)
            return
        }
        withAnimation(NookTheme.reveal) {
            replyingTo = nil
            editing = bubble
        }
        reply = bubble.text
        replyFocused = true
    }

    /// ↑ in the empty field: your newest message with text goes into the field to change it.
    private func editLastMessage() -> Bool {
        guard let mine = bubbles.last(where: { $0.fromMe && !$0.local && !$0.text.isEmpty && $0.poll == nil && $0.call == nil }),
              abilities.canEdit(sentAt: mine.date) else { return false }
        edit(mine)
        return true
    }

    /// The changed text goes to your message; when it fails the text stays in the field to try again.
    private func sendEdit(_ bubble: ChatBubble, route: ChatRoute) {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text != bubble.text else {
            withAnimation(NookTheme.reveal) { editing = nil }
            reply = ""
            return
        }
        notice = nil
        // The change is let go first, so the emptied field is the chat's draft again.
        withAnimation(NookTheme.reveal) { editing = nil }
        reply = ""
        enqueue {
            do {
                try await app.editInChat(bubble, text: text, route: route, name: entry.name)
            } catch {
                if reply.isEmpty { reply = text }
                notice = error.localizedDescription
            }
        }
    }

    /// Your message goes for everyone in the chat, once you confirmed it.
    /// Deletes for everyone, one message after the other; the first that fails says why under the field, the rest go on.
    private func delete(_ bubbles: [ChatBubble]) {
        guard let route else { return }
        Task { @MainActor in
            var failure: String?
            for bubble in bubbles {
                do {
                    try await app.deleteInChat(bubble, route: route, name: entry.name)
                } catch {
                    if failure == nil { failure = error.localizedDescription }
                }
            }
            if let failure { notice = failure }
        }
    }

    /// Pins, mutes or archives the chat in its app; a failure shows under the field.
    private func change(_ action: @escaping () async throws -> Void) {
        Task { @MainActor in
            do { try await action() } catch { notice = error.localizedDescription }
        }
    }

    /// A chat with no messages here yet (one its app lists, still loading): says so instead of an empty space.
    private var emptyChat: some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            ChatsFace(entry: entry, size: 56)
            Text(entry.name)
                .font(NookTheme.TextStyle.title)
                .foregroundStyle(NookTheme.paper)
            Text(tr("chats.detail.empty", appName))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, NookTheme.Spacing.xxxl)
    }

    /// Who and where on top: the picture, the name, and under it the app, the group's people, someone typing, and where
    /// the chat stands; opening the app and the rest of the actions on the right. The same for every app.
    private func header(hasMessages: Bool) -> some View {
        HStack(spacing: NookTheme.Spacing.md) {
            if let onBack { PanelBackButton(action: onBack) }
            // The face and the name open the chat's info, as in a chat app.
            Button { infoOpen = true } label: {
                ChatsFace(entry: entry, size: 36)
            }
            .buttonStyle(.nookPlain)
            .pointerStyle(.link)
            .accessibilityLabel(tr("chats.info.open"))
            .popover(isPresented: $infoOpen, arrowEdge: .bottom) { infoSheet }
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                Button { infoOpen = true } label: {
                    Text(entry.name)
                        .font(NookTheme.TextStyle.title)
                        .foregroundStyle(NookTheme.paper)
                        .nookTipWhenCut(entry.name)
                        .underline(nameHovering)
                }
                .buttonStyle(.nookPlain)
                .onHover { nameHovering = $0 }
                .pointerStyle(.link)
                HStack(spacing: NookTheme.Spacing.xs) {
                    if let typingLine = typing.line(entry.id) {
                        // Someone typing says so where the chat's details are, as a chat app's header does.
                        Text(typingLine)
                            .font(NookTheme.TextStyle.detail)
                            .foregroundStyle(NookTheme.mint)
                            .lineLimit(1)
                            .transition(.opacity)
                    } else {
                        headerDetails(hasMessages: hasMessages)
                    }
                }
                .animation(NookTheme.reveal, value: typing.line(entry.id))
            }
            Spacer(minLength: NookTheme.Spacing.sm)
            // Calling where the chat's app calls, and opening the app, stay in sight; the rest waits in the "…" menu.
            if app.canCallChat(entry) {
                ToolbarIconButton("phone", tr("chats.call.voice")) { app.startChatCall(entry, kind: .voice) }
                ToolbarIconButton("video", tr("chats.call.video")) { app.startChatCall(entry, kind: .video) }
            }
            ToolbarIconButton("arrow.up.forward.app", tr("chats.openApp", appName)) { app.openChatApp(entry.app) }
            moreMenu
        }
    }

    /// Who the chat is with, calling them, what their app said, the groups you share and what can be done with the chat.
    private var infoSheet: some View {
        ChatsInfoSheet(entry: entry, capture: capture,
                       openChat: { app.showChats(ChatsFocus(chat: $0)) },
                       run: change,
                       remove: { inApp in
                           guard let thread = app.chatThread(entry) else { return }
                           removingInApp = inApp
                           removing = thread
                       },
                       afterArchive: onClose,
                       close: { infoOpen = false })
    }

    /// The app (and whether Nook reads it or only saw its notifications), the group's people, and where it stands.
    @ViewBuilder
    private func headerDetails(hasMessages: Bool) -> some View {
        // A chat a bridge reads is the app's own; any other is what its notifications showed.
        Text(route == nil && !capture.bridged.contains(entry.app) ? tr("chats.fromNotifications", appName) : appLine)
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(NookTheme.textTertiary)
            .lineLimit(1)
        // A group's people, or what a person's app says of them: how many, and a click shows the chat's info.
        if ChatInfoButton.shows(members: entry.members, profile: entry.profile) {
            headerDot
            ChatInfoButton(members: entry.members ?? [], profile: entry.profile,
                           isGroup: entry.kind == .group || (entry.members?.count ?? 0) > 1 || entry.profile?.admins != nil) {
                infoOpen = true
            }
        }
        // Read but not new: where it stands, small, instead of a strip above the answer field.
        if !shownRead.isUnread && !entry.lastIsMine && hasMessages {
            headerDot
            ChatReadStatus(state: shownRead, appName: appName, handoff: app.chatReadHandoff(entry),
                           markReadInApp: { app.markChatReadInApp(entry) })
        }
    }

    private var headerDot: some View {
        Text("·")
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(NookTheme.textTertiary)
            .accessibilityHidden(true)
    }

    /// Read or unread by hand, the same for every chat (as its row's menu), what its app lets Nook do there, and removing
    /// the chat: from Nook only, or deleted in its app as well where the app lets Nook (both after a yes).
    private var moreMenu: some View {
        Menu {
            if entry.read.isUnread {
                Button(tr("chats.markReadInNook")) { app.markChatReadInNook(entry) }
            }
            if entry.read != .read {
                Button(tr("chats.markReadInApp", appName)) { app.markChatReadInApp(entry) }
            }
            if !entry.read.isUnread {
                Button(tr("chats.markUnread"), action: onMarkUnread)
            }
            ChatAppActions(entry: entry, app: app, run: change, afterArchive: onClose) { thread, inApp in
                removingInApp = inApp
                removing = thread
            }
        } label: {
            Image(icon: "ellipsis")
                .font(NookTheme.font(11, .semibold))
                .foregroundStyle(NookTheme.textSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .composerMenu()
        .accessibilityLabel(tr("chat.moreActions"))
        .confirmDelete($removing, question: { _ in tr("confirm.deleteChat", entry.name) },
                       detail: removingInApp ? tr("chats.deleteInApp.detail", appName) : tr("confirm.deleteChat.detail"),
                       confirmTitle: removingInApp ? tr("chats.deleteInApp", appName) : tr("chats.remove")) { thread in
            guard removingInApp, let route else { return capture.remove(thread) }
            change {
                try await app.deleteChatInApp(route: route, thread: thread, name: entry.name)
                onClose()
            }
        }
    }

    /// One field for every chat: what you type goes to a chat Nook can write in (WhatsApp, Telegram, an app the chat helper links),
    /// or is copied for the app of any other chat; "@nook …" lets Nook write the message first, into this field, for
    /// you to read before it goes anywhere; "@agent …" opens the new-session composer with this chat as context instead.
    /// Where Nook can write, the field takes more than text, as the app's own does:
    /// photos, videos, GIFs, stickers, files, a voice message, a poll, a place, a contact, an emoji.
    @ViewBuilder
    private func footer(bubbles: [ChatBubble]) -> some View {
        let route = self.route
        let sends = app.chatSends(route)
        // Something new and its steps sit in the tray above the box, as an agent's queued messages do; once read in
        // Nook, where it stands moves to the header, so the tray is gone.
        let field = ChatReplyField(
            text: $replyState.text, notice: $notice, focus: $replyFocused,
            placeholder: route == nil ? tr("chats.reply.copyPrompt", entry.name) : tr("chats.reply.prompt", entry.name),
            sendSymbol: route == nil ? "doc.on.doc" : "arrow.up",
            sendLabel: route == nil ? tr("chats.reply.copy", appName) : tr("chats.send"),
            recipient: entry.name,
            quote: editing.map { BubbleQuote(sender: tr("chat.editing"), text: $0.text, mine: true) }
                ?? replyingTo?.quote(contact: entry.name),
            cancelQuote: {
                withAnimation(NookTheme.reveal) {
                    // The change is let go first, so the emptied field is the chat's draft again.
                    let wasEditing = editing != nil
                    editing = nil
                    if wasEditing { reply = "" }
                    replyingTo = nil
                }
            },
            onEscape: escape,
            draft: { instruction, onLookup in
                let transcript = ChatBubble.transcript(Array(bubbles.suffix(30)), contact: entry.name)
                return try await app.draftChatMessage(app: appName, chat: entry.name, transcript: transcript,
                                                      instruction: instruction, onLookup: onLookup)
            },
            send: {
                if let editing, let route {
                    sendEdit(editing, route: route)
                } else if let route {
                    send(via: route)
                } else {
                    copyForApp()
                }
            })
            .runsActions { await app.runDraftActions($0) }
            .editsLastMessage(abilities.edit && route != nil ? editLastMessage : nil)
            .walksFiles { offset in
                guard composer.files.count > 1 else { return false }
                composer.edits.move(offset, in: composer.files)
                return true
            }
            .tags { app.chatTagPeople(route, name: entry.name) }
            .completes { .chat(entry.name, bubbles: bubbles) }
            // "@agent …": the new-session composer with the task and this chat, as far back as chosen.
            .handsToAgent(lines: { AppModel.agentLines(bubbles, contact: entry.name) }) { [entry, appName] instruction, lines in
                app.handChatToAgent(app: appName, chat: entry.name, instruction: instruction, lines: lines)
            }
            .suggestsReply(ChatReplySuggestion.turn(chat: entry.id, bubbles: bubbles)) {
                let transcript = ChatBubble.transcript(Array(bubbles.suffix(30)), contact: entry.name)
                return await app.suggestChatReply(app: appName, chat: entry.name, transcript: transcript)
            }
            .suggestsActions(ChatActionSuggestion.turn(chat: entry.id, bubbles: bubbles),
                             place: .chat(app: appName, name: entry.name)) {
                ChatActionSuggestion.lines(bubbles, contact: entry.name)
            }
            .tray(shownRead.isUnread
                ? AnyView(ChatReadLine(state: shownRead, appName: appName, handoff: app.chatReadHandoff(entry),
                                       markReadInNook: { app.markChatReadInNook(entry) },
                                       markReadInApp: { app.markChatReadInApp(entry) }))
                : limitsLine(route: route))
        let _ = composer.accept(sends: sends, rules: app.chatFileRules(route))
        if sends.isEmpty {
            field
        } else {
            field.extras(
                pending: composer.hasFiles,
                replacing: composer.recorder.recording
                    ? AnyView(ChatRecordingBar(recorder: composer.recorder) { sendItem(.file($0)) }) : nil,
                paste: { composer.paste() },
                leading: {
                    ChatAttachMenu(model: composer, sends: sends)
                    ChatEmojiButton(text: $replyState.text)
                },
                above: {
                    // Only while the sticker shelf is open: this is built with every key you type, and finding the
                    // stickers walks the whole chat.
                    ChatComposerPanels(model: composer, sends: sends,
                                       chatStickers: composer.panel == .stickers ? shelfItems(bubbles) : []) { sendItem($0) }
                },
                idle: {
                    ChatMicButton(recorder: composer.recorder) { notice = $0.localizedDescription }
                })
        }
    }

    /// What waits goes to the chat (to the quoted message, when one is), after your own Return or click: the files
    /// first (`AppModel.sendChatFiles`), the typed text as the caption of the first one that takes a caption, else as a
    /// message after them. It leaves the field at once; while files go, a line over the field counts them. One file that
    /// fails does not stop the rest: the ones that did not go wait again with why, and text that went nowhere is back
    /// in the field. Text alone is in the chat
    /// the moment you send it (`ChatOutbox`), with a clock until its app took it.
    private func send(via route: ChatRoute) {
        // A pasted picture still being written goes with this message: sending now would leave it for the next one. So
        // does what you did to a picture; when that cannot be made, nothing goes and the composer says why.
        guard composer.pendingPictures == 0, !composer.hasEdits else {
            let generation = composer.pictureGeneration
            Task { @MainActor in
                await composer.picturesSaved()
                guard await composer.applyEdits(), composer.pictureGeneration == generation else { return }
                send(via: route)
            }
            return
        }
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = composer.files
        guard !text.isEmpty || !files.isEmpty else { return }
        notice = nil
        reply = ""
        let quoted = replyingTo?.id
        withAnimation(NookTheme.reveal) { replyingTo = nil }
        for file in files { composer.sent(.file(file)) }
        replyFocused = true
        let chat = entry.id
        let shown = files.isEmpty
            ? outbox.add(text, quote: quoted.flatMap { id in bubbles.first { $0.id == id } }?.quote(contact: entry.name),
                         chat: chat, shown: bubbles)
            : nil
        if !files.isEmpty { withAnimation(NookTheme.reveal) { composer.batch.add(files.count) } }
        // Files that did not go wait again only in the chat they were meant for.
        let generation = composer.pictureGeneration
        enqueue {
            if files.isEmpty {
                do {
                    try await app.sendChatText(text, route: route, chat: entry.name, replyTo: quoted, thread: entry.id)
                    if let shown { outbox.sent(shown, chat: chat) }
                } catch {
                    if let shown { outbox.failed(shown, chat: chat) }
                    if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reply = text }
                    if let quoted, replyingTo == nil { replyingTo = bubbles.first { $0.id == quoted } }
                    notice = tr("whatsapp.card.notSent", error.localizedDescription)
                }
                return
            }
            // Every file goes, also after one that failed; the ones that did not go wait again, with why.
            let outcome = await app.sendChatFiles(files, text: text, route: route, chat: entry.name, replyTo: quoted,
                                                  thread: entry.id) { step in
                guard composer.pictureGeneration == generation else { return }
                if case .finished = step {
                    withAnimation(NookTheme.reveal) { composer.batch.apply(step) }
                } else {
                    composer.batch.apply(step)
                }
            }
            guard composer.pictureGeneration == generation else { return }
            if !outcome.unsentText.isEmpty, reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reply = outcome.unsentText
            }
            composer.restore(outcome.failed.map(\.file))
            if outcome.failed.count == files.count, let quoted, replyingTo == nil {
                replyingTo = bubbles.first { $0.id == quoted }
            }
            if let first = outcome.failed.first {
                notice = files.count == 1
                    ? tr("whatsapp.card.notSent", first.error.localizedDescription)
                    : tr("chat.compose.someNotSent", outcome.failed.count, files.count, first.error.localizedDescription)
            } else if let error = outcome.textError {
                notice = tr("whatsapp.card.notSent", error.localizedDescription)
            }
        }
    }

    /// One thing sent at once, after your own click: a poll, a place, a contact, a sticker, a voice message. It goes
    /// straight away, as text does.
    private func sendItem(_ item: ChatOutgoing) {
        guard let route = self.route else { return }
        notice = nil
        let quoted = replyingTo?.id
        let poll = composer.poll
        composer.sent(item)
        if quoted != nil { withAnimation(NookTheme.reveal) { replyingTo = nil } }
        enqueue {
            do {
                try await app.sendChatItem(item, route: route, chat: entry.name, replyTo: quoted, thread: entry.id)
            } catch {
                // A poll you wrote is not lost: its form comes back as it was.
                if case .poll = item { composer.poll = poll; composer.panel = .poll }
                notice = tr("whatsapp.card.notSent", error.localizedDescription)
            }
        }
    }

    /// Runs a send after the ones still going, so the chat gets your messages in the order you sent them.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let before = sending
        sending = Task { @MainActor in
            await before?.value
            await work()
        }
    }

    /// Nook cannot write in this app: the text goes on the clipboard and the app opens, to paste it there.
    private func copyForApp() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        reply = ""
        notice = tr("chats.reply.copied", appName)
        app.openChatApp(entry.app)
    }

    /// A file opens in Quick Look, the same for every app (`AppModel.openChatFile`): from this Mac when Nook has it,
    /// else fetched or opened in its app; the chat says so while it is fetched, and why when it cannot.
    private func open(_ bubble: ChatBubble) {
        if bubble.file == nil, let name = bubble.attachment { notice = tr("whatsapp.file.opening", name) }
        Task { @MainActor in
            do {
                try await app.openChatFile(bubble, in: entry)
                if bubble.file == nil, bubble.attachment != nil { notice = nil }
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    /// Whether the chat may have older messages to scroll back to, as its app keeps them.
    private var canLoadOlder: Bool { app.canLoadOlderChat(entry) }

    private func loadOlder() async -> Bool { await app.loadOlderChat(entry) }

    /// Most pages of older messages fetched to reach a message a search hit opens the chat on.
    private static let revealPages = 20
}
