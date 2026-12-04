import Foundation

/// An email drafted by Nook. Can be edited in chat and sent with one click.
struct MailDraft: Identifiable, Equatable {
    /// `dismissed`: closed in chat without sending; folds to one line and can be reopened.
    enum State: Equatable { case draft, sending, sent, opened, dismissed, failed(String) }

    let id = UUID()
    var to: String
    var cc: String
    var subject: String
    var body: String
    /// Blind copies: they get the mail without the others seeing their address.
    var bcc: String = ""
    /// The account to send from, when the user named one. Empty: Mail's default account.
    var from: String = ""
    /// Files on this Mac that go with it, attached at the end of its text.
    var attachments: [String] = []
    /// The Message-ID of the mail this answers (from inbox_mail, search_mail or read_mail). Set: Mail sends it as a reply
    /// to that message, in its thread and from the account it came to; empty, or a message Mail cannot find: a new mail.
    var replyTo: String = ""
    /// A calendar invitation goes with it (`invite.ics` in `attachments`). Kept so the file is written again with the
    /// recipients as they are when the user sends it, also after they changed To or Cc in the draft.
    var invite: CalendarInvite.Event?
    /// A draft an agent already saved in the user's mailbox (a ```mail block with `Draft: <link>`): the card shows it
    /// read-only and opens it there, so it is never sent a second time as a new mail.
    var savedDraft: URL?
    var state: State = .draft

    /// Not sent, opened or closed yet.
    var isOpen: Bool {
        switch state {
        case .draft, .failed: return true
        case .sending, .sent, .opened, .dismissed: return false
        }
    }

    /// The same mail written again: to the same people, or with the same subject.
    func isVersion(of other: MailDraft) -> Bool {
        func people(_ text: String) -> Set<String> { Set(MailSender.addresses(text).map { $0.lowercased() }) }
        func topic(_ text: String) -> String {
            text.lowercased()
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"^((re|fw|fwd|aw|wg|tr|rv)\s*:\s*)+"#, with: "", options: .regularExpression)
        }
        // Answers to two different messages are two mails, also to the same person; a new answer to the same one replaces it.
        if !replyTo.isEmpty, !other.replyTo.isEmpty { return replyTo == other.replyTo }
        let recipients = people(to)
        if !recipients.isEmpty, recipients == people(other.to) { return true }
        let ownTopic = topic(subject)
        return !ownTopic.isEmpty && ownTopic == topic(other.subject)
    }
}

/// A single message in the conversation with Nook.
struct ChatMessage: Identifiable {
    enum Role { case user, nook }
    enum PlanState: Equatable { case pending, running, done(String), cancelled, failed(String) }

    let id = UUID()
    var role: Role
    var text: String
    /// Pictures sent with a question. Kept for this session only: they are not saved with the conversation.
    var images: [ImageAttachment] = []
    var date = Date()
    /// Goes up with every change (`NookChat.update`), so a message view redraws only when its own message changed.
    var revision = 0
    /// What Nook is currently doing (e.g. "Looking at your screen..."), while streaming text.
    var status = ""
    var streaming = false
    var isError = false
    /// A question a scheduled task asked (`ScheduledTaskTarget.nook`), not one the user typed: shown as the run's marker.
    var scheduled = false
    /// Context attached without tools: screen content, a Shelf file.
    var sources: [String] = []
    /// What Nook consulted for this answer, with outcome per source.
    var retrieval: [RetrievalStep] = []
    /// Numbered references retrieved by Nook; answer cites them as [1], [2].
    var references: [SourceReference] = []
    /// Sources whose summary was included in full (others as a single line).
    var contextSources: [String] = []
    /// Allowed sources if restricted by user ("Only Calendar and Mail").
    var scopeLabel = ""
    /// Notices for the user regarding this answer, e.g. unreadable sources.
    var notices: [String] = []
    /// The filtered note this answer was written from (`PrivateBrief`): exactly what left the Mac of what stays on it.
    var privateBrief = ""
    var charts: [ChatChart] = []
    var mails: [MailDraft] = []
    /// The step-by-step plan Nook keeps while it works through a request (`update_plan`), shown as a checklist.
    var tasks: [RunTaskStep] = []
    /// Actions proposed by Nook; only executed after user approval.
    var actions: [PlannedAction] = []
    var planState: PlanState = .pending
    /// Status per step in the plan: outcome, whether included, and validation issues.
    var actionStates: [ActionStepState] = []
    var actionIncluded: [Bool] = []
    var actionProblems: [[String]] = []
    /// Restored from disk: the plan shows what was proposed and how each step ended, but can no longer run.
    var planArchived = false
    /// Follow-up suggestions ("Add to my calendar"), shown as buttons below answer.
    var offers: [String] = []

    /// Whether this answer was built from one of these sources: looked up, cited, in the context it was written from,
    /// or (for the screen) read from a window.
    func used(anyOf ids: Set<String>) -> Bool {
        if retrieval.contains(where: { step in step.sourceID.map { ids.contains($0) } ?? false }) { return true }
        if references.contains(where: { ids.contains($0.sourceID) }) { return true }
        let titles = Set(ids.map { SourceCatalog.title($0) })
        if contextSources.contains(where: { titles.contains($0) }) { return true }
        return ids.contains(SourceCatalog.screen) && !sources.isEmpty
    }

    /// Representation of this turn for LLM history: text plus actions/outcomes.
    var historyText: String {
        var parts: [String] = []
        if !text.isEmpty { parts.append(text) }
        if !tasks.isEmpty {
            let steps = tasks.map { "\($0.text) (\($0.status == .done ? "done" : "not done"))" }
            parts.append("[plan: \(steps.joined(separator: "; "))]")
        }
        for chart in charts { parts.append("[chart displayed: \(chart.title)]") }
        for mail in mails {
            let state: String
            switch mail.state {
            case .sent: state = "sent"
            case .opened: state = "opened in Mail"
            case .dismissed: state = "closed by the user without sending"
            default: state = "not yet sent"
            }
            parts.append("[draft email to \(mail.to.isEmpty ? "?" : mail.to), subject \"\(mail.subject)\", \(state)]")
        }
        if !retrieval.isEmpty {
            let searched = retrieval.map { step -> String in
                switch step.outcome {
                case .failed(let error): return "\(step.sourceTitle) (error: \(error))"
                case .empty: return "\(step.sourceTitle) (nothing found)"
                default: return step.sourceTitle + (step.query.isEmpty ? "" : " \"\(step.query)\"")
                }
            }
            parts.append("[searched: \(searched.joined(separator: ", "))]")
        }
        if !references.isEmpty {
            // So follow-up questions ("send that to the same person") retain context.
            let list = references.prefix(8).map { "[\($0.number)] \($0.title)" + ($0.detail.isEmpty ? "" : " — \($0.detail)") }
            parts.append("[sources for this reply: \(list.joined(separator: "; "))]")
        }
        if !actions.isEmpty {
            let state: String
            switch planState {
            case .pending, .running: state = "waiting for approval"
            case .done: state = "completed"
            case .cancelled: state = "cancelled by user"
            case .failed(let error): state = "partially failed: \(error)"
            }
            var steps: [String] = []
            for (index, action) in actions.enumerated() {
                let outcome: String
                switch index < actionStates.count ? actionStates[index] : .pending {
                case .done(let result): outcome = "completed: \(result)"
                case .verified(let result): outcome = "completed and confirmed: \(result)"
                case .approved: outcome = "approved, not yet run"
                case .failed(let error): outcome = "failed: \(error)"
                case .notRun: outcome = "not executed"
                case .skipped: outcome = "skipped by user"
                case .duplicate(let when): outcome = "not repeated, already executed on \(when)"
                case .running: outcome = "running"
                case .pending: outcome = planState == .cancelled ? "cancelled" : "pending"
                }
                let name = action.tool.isEmpty ? action.summary ?? "" : "\(action.tool) \(Self.compactInput(action.input))"
                steps.append("\(index + 1). \(name) → \(outcome)")
            }
            parts.append("[proposed actions — \(state)]\n" + steps.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n")
    }

    /// Compact action input representation for model history.
    static func compactInput(_ input: [String: Any]) -> String {
        let pairs = input.keys.sorted().compactMap { key -> String? in
            guard let value = input[key] else { return nil }
            let text = "\(value)".replacingOccurrences(of: "\n", with: " ")
            return "\(key)=\(text.count > 120 ? String(text.prefix(119)) + "…" : text)"
        }
        return "(" + pairs.joined(separator: ", ") + ")"
    }
}

/// A single Nook conversation with its own history. Multiple conversations can run concurrently.
struct Conversation: Identifiable, ConversationListItem {
    enum Status { case working, waiting, unread, idle }

    let id: UUID
    var title: String
    var created: Date
    var updated: Date
    var messages: [ChatMessage] = []
    var busy = false
    /// Questions you asked while Nook was still answering, sent one by one after the answer. Kept only while Nook runs.
    var queue = MessageQueue()
    /// Pictures that go with a queued question, by its id.
    var queuedImages: [UUID: [ImageAttachment]] = [:]
    /// Finished in background while looking elsewhere.
    var unread = false
    /// Scope of sources this conversation can use (picker next to input field).
    var scope = SourceScope.automatic
    /// Kept at the top of the list.
    var pinned = false
    /// Out of the active list but kept; found again through the archive.
    var archived = false
    /// The scheduled task whose run Nook answered here (`ScheduledTaskTarget.nook`): the list shows a clock and the
    /// conversation the task's bar.
    var scheduledTaskID: UUID?

    var isEmpty: Bool { messages.isEmpty }
    var asksAttention: Bool { status != .idle }
    var isScheduledRun: Bool { scheduledTaskID != nil }

    /// While Nook answers: when you asked, so the list and the header can show how long it has been going.
    var turnStarted: Date? { busy ? messages.last(where: { $0.role == .user })?.date : nil }

    /// Conversation status indicator.
    var status: Status {
        if busy { return .working }
        // Only what Nook proposed since your last message: a plan or draft you moved past is not waiting for you anymore.
        let lastAsked = messages.lastIndex { $0.role == .user } ?? -1
        let waiting = messages[(lastAsked + 1)...].contains { message in
            (!message.actions.isEmpty && message.planState == .pending && !message.planArchived)
                || message.mails.contains { $0.state == .draft }
        }
        if waiting { return .waiting }
        return unread ? .unread : .idle
    }

    private static let markdownStripSet = CharacterSet(charactersIn: "#*_`>|")

    /// Single-line preview: last message from Nook.
    /// Nook's last answer in full, for a notice that shows all of it ("" before Nook answered).
    var lastAnswer: String {
        messages.last(where: { $0.role == .nook && !$0.text.isEmpty })?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The last answer with its sources and offers, as the notch's card shows it (`NookAnswerView`); nil without one.
    var lastNookAnswer: NookAnswer? {
        guard let last = messages.last(where: { $0.role == .nook && !$0.text.isEmpty }) else { return nil }
        return NookAnswer(text: last.text.trimmingCharacters(in: .whitespacesAndNewlines), references: last.references, offers: last.offers)
    }

    var preview: String {
        guard let last = messages.last(where: { $0.role == .nook && !$0.text.isEmpty }) else { return "" }
        // One line for a notification or the strip: the citations' numbers mean nothing there.
        let sample = Self.withoutCitations(last.text, keeping: 240).replacingOccurrences(of: "\n", with: " ")
        let cleaned = String(sample.unicodeScalars.filter { !Self.markdownStripSet.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(80))
    }

    /// The first `length` characters of `text` with every citation taken out, as `Citations.sanitize` of the whole text
    /// gives them. Only its start is read: the preview keeps 80 characters, and running the citation search over a long
    /// answer on every redraw of a list cost far more than that. The start is cut before its last "[", so a citation is
    /// never cut in half (its digits would be left behind); a citation holds no "[", so every one before the cut is
    /// whole. The spaces before the cut go too, since a citation after it would take them out. When the citations took
    /// out so much that fewer than `length` characters are left, the whole text is read.
    static func withoutCitations(_ text: String, keeping length: Int) -> String {
        var head = text.prefix(length + 160)
        if head.endIndex < text.endIndex {
            if let open = head.lastIndex(of: "[") { head = head[..<open] }
            // A citation taken out takes the spaces before it along: they may belong to one after the cut.
            while head.last == " " { head = head.dropLast() }
        }
        guard head.endIndex < text.endIndex else { return String(Citations.sanitize(text, valid: []).prefix(length)) }
        let clean = Citations.sanitize(String(head), valid: [])
        guard clean.count > length else { return String(Citations.sanitize(text, valid: []).prefix(length)) }
        return String(clean.prefix(length))
    }

    /// Extracts a concise title from the initial user prompt.
    static func title(from question: String) -> String {
        var text = question.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "?!. "))
        guard text.count > 40 else { return text.prefix(1).uppercased() + text.dropFirst() }
        let cut = text.prefix(40)
        let end = cut.lastIndex(of: " ") ?? cut.endIndex
        let short = String(cut[..<end])
        return short.prefix(1).uppercased() + short.dropFirst() + "…"
    }
}

/// Manages all conversations, persisted locally to disk.
@MainActor
final class NookChat: ObservableObject {
    @Published private(set) var conversations: [Conversation] = []
    @Published private(set) var activeID: UUID?
    /// Goes up each time you ask for a new conversation, also when the empty one on screen stays (`activeID` does not
    /// change then): the chat gives its box the keyboard on it.
    @Published private(set) var composerFocusRequests = 0
    private(set) var lastActivity = Date.distantPast
    private var saveTask: Task<Void, Never>?
    private static let saveQueue = DispatchQueue(label: "nl.imdigital.nook.chatsave", qos: .utility)

    private let maxMessages = 80
    /// The saved conversations have been read. Until then nothing is written, so an early save can never replace the file.
    private var loaded = false

    init() {
        load()
    }

    /// The sources you last chose in a chat: a new chat starts with them instead of falling back to automatic.
    var lastScope: SourceScope {
        guard let data = UserDefaults.standard.data(forKey: Self.lastScopeKey),
              let scope = try? JSONDecoder().decode(SourceScope.self, from: data) else { return .automatic }
        return scope
    }
    private static let lastScopeKey = "chat.lastScope"

    // MARK: Read

    var active: Conversation? { activeID.flatMap { conversation($0) } }
    var messages: [ChatMessage] { active?.messages ?? [] }
    var isEmpty: Bool { messages.isEmpty }
    /// Whether active conversation is busy.
    var busy: Bool { active?.busy ?? false }
    /// Whether any conversation is busy.
    var anyBusy: Bool { conversations.contains { $0.busy } }

    /// Non-empty, not archived conversations: pinned first, then newest first.
    var history: [Conversation] {
        ConversationList.visible(conversations.filter { !$0.isEmpty || $0.busy }, query: "", showArchived: false)
    }

    /// The list as shown: with a search, and optionally the archive instead.
    func list(query: String, showArchived: Bool) -> [Conversation] {
        guard query.isEmpty else {
            return ConversationList.visible(conversations.filter { !$0.isEmpty || $0.busy }, query: query, showArchived: showArchived)
        }
        let order = listOrder()
        let ids = showArchived ? order.archived() : order.active
        guard !ids.isEmpty else { return [] }
        let byID = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    /// How many `list` would give, without sorting them: the archive shelf shows its count while it is closed.
    func count(query: String, showArchived: Bool) -> Int {
        guard query.isEmpty else {
            return ConversationList.matching(conversations.filter { !$0.isEmpty || $0.busy }, query: query, showArchived: showArchived).count
        }
        let order = listOrder()
        return showArchived ? order.archivedCount : order.active.count
    }

    /// What decides a conversation's place in the list without a search: whether it is listed, archived or pinned, and
    /// when it was last touched. A streamed chunk changes none of these (`update` leaves `updated` alone while streaming).
    /// Sorted by `ConversationList` itself, so the order is the one a search-less `visible` gives.
    private struct ListSlot: Equatable, ConversationListItem {
        let id: UUID
        let listed: Bool
        let archived: Bool
        let pinned: Bool
        let updated: Date
        var title: String { "" }
        var preview: String { "" }
        var busy: Bool { false }
    }

    /// The order of the list without a search, kept until a conversation's place in it changes (`ListSlot`). The list,
    /// the count of the archive and the ring around Nook ask for it on every redraw, and `conversations` publishes for
    /// every streamed chunk: filtering and sorting every conversation each time was most of what drawing the list cost.
    /// The ids are kept, not the conversations, so what a row shows (its preview, its status) is always the latest.
    private final class ListOrder {
        let slots: [ListSlot]
        let active: [UUID]
        let archivedCount: Int
        private var sortedArchive: [UUID]?
        private let sortArchive: () -> [UUID]

        init(slots: [ListSlot], active: [UUID], archivedCount: Int, sortArchive: @escaping () -> [UUID]) {
            self.slots = slots
            self.active = active
            self.archivedCount = archivedCount
            self.sortArchive = sortArchive
        }

        /// The archive (up to 500) is sorted only once something shows it.
        func archived() -> [UUID] {
            if let sortedArchive { return sortedArchive }
            let sorted = sortArchive()
            sortedArchive = sorted
            return sorted
        }
    }
    private var listOrderMemo: ListOrder?

    private func listOrder() -> ListOrder {
        let slots = conversations.map {
            ListSlot(id: $0.id, listed: !$0.isEmpty || $0.busy, archived: $0.archived, pinned: $0.pinned, updated: $0.updated)
        }
        if let memo = listOrderMemo, memo.slots == slots { return memo }
        let listed = slots.filter(\.listed)
        let active = ConversationList.visible(listed, query: "", showArchived: false).map(\.id)
        let archivedCount = listed.lazy.filter(\.archived).count
        let memo = ListOrder(slots: slots, active: active, archivedCount: archivedCount) {
            ConversationList.visible(listed, query: "", showArchived: true).map(\.id)
        }
        listOrderMemo = memo
        return memo
    }

    var hasArchived: Bool { conversations.contains { $0.archived && !$0.isEmpty } }

    /// Active recently? Prevents panel from closing automatically.
    var isRecentlyActive: Bool { anyBusy || Date().timeIntervalSince(lastActivity) < 180 }

    func conversation(_ id: UUID) -> Conversation? {
        conversations.first { $0.id == id }
    }

    func isBusy(_ id: UUID) -> Bool { conversation(id)?.busy ?? false }

    func message(_ id: UUID) -> ChatMessage? {
        for conversation in conversations {
            if let message = conversation.messages.first(where: { $0.id == id }) { return message }
        }
        return nil
    }

    /// Finds the conversation ID containing the given message.
    func conversationID(of messageID: UUID) -> UUID? {
        conversations.first { $0.messages.contains { $0.id == messageID } }?.id
    }

    // MARK: Conversations

    /// Returns active conversation, creating one if needed.
    @discardableResult
    func ensureActive() -> UUID {
        if let activeID, conversation(activeID) != nil { return activeID }
        return startNew()
    }

    /// Starts a new conversation, reusing current if empty.
    @discardableResult
    func startNew() -> UUID {
        if let current = active, current.isEmpty, !current.busy { return current.id }
        conversations.removeAll { $0.isEmpty && !$0.busy }
        var conversation = Conversation(id: UUID(), title: tr("nooks.new"), created: Date(), updated: Date())
        conversation.scope = lastScope
        conversations.append(conversation)
        activeID = conversation.id
        trim()
        scheduleSave()
        return conversation.id
    }

    /// Asks the chat on screen to put the keyboard in its box.
    func requestComposerFocus() {
        composerFocusRequests &+= 1
    }

    /// A new conversation that does not take over the one on screen: a question asked from the iPhone companion.
    @discardableResult
    func startInBackground() -> UUID {
        conversations.removeAll { $0.isEmpty && !$0.busy && $0.id != activeID }
        var conversation = Conversation(id: UUID(), title: tr("nooks.new"), created: Date(), updated: Date())
        conversation.scope = lastScope
        conversations.append(conversation)
        trim()
        scheduleSave()
        return conversation.id
    }

    func select(_ id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].unread = false
        activeID = id
        // Empty abandoned conversations do not need to be retained.
        conversations.removeAll { $0.isEmpty && !$0.busy && $0.id != id }
        scheduleSave()
    }

    func delete(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        if activeID == id { activeID = history.first?.id }
        scheduleSave()
    }

    /// The latest conversation a scheduled task's runs answered in; nil before its first run or after the user deleted
    /// them all.
    func conversation(forTask task: UUID) -> Conversation? {
        conversations.filter { $0.scheduledTaskID == task }.max { $0.updated < $1.updated }
    }

    /// Marks a run's conversation as the task's (the list's clock, the bar over it) and its question as the run's own,
    /// not one the user typed.
    func markScheduledRun(_ id: UUID, task: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].scheduledTaskID = task
        if let first = conversations[index].messages.firstIndex(where: { $0.role == .user }) {
            conversations[index].messages[first].scheduled = true
        }
        scheduleSave()
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = index(of: id), !trimmed.isEmpty else { return }
        conversations[index].title = String(trimmed.prefix(80))
        scheduleSave()
    }

    func togglePin(_ id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].pinned.toggle()
        if conversations[index].pinned { conversations[index].archived = false }
        scheduleSave()
    }

    func setArchived(_ archived: Bool, _ id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].archived = archived
        if archived { conversations[index].pinned = false }
        if archived, activeID == id { activeID = history.first?.id }
        scheduleSave()
    }

    func markUnread(_ id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].unread = true
        scheduleSave()
    }

    // MARK: Several at once

    func setUnread(_ unread: Bool, _ ids: Set<UUID>) {
        for index in conversations.indices where ids.contains(conversations[index].id) {
            conversations[index].unread = unread
        }
        scheduleSave()
    }

    /// Pins or unpins; a pinned conversation leaves the archive, as with one.
    func setPinned(_ pinned: Bool, _ ids: Set<UUID>) {
        for index in conversations.indices where ids.contains(conversations[index].id) {
            conversations[index].pinned = pinned
            if pinned { conversations[index].archived = false }
        }
        scheduleSave()
    }

    /// Archives or brings back; a conversation Nook is still answering stays where it is.
    func setArchived(_ archived: Bool, _ ids: Set<UUID>) {
        for index in conversations.indices where ids.contains(conversations[index].id) && !conversations[index].busy {
            conversations[index].archived = archived
            if archived { conversations[index].pinned = false }
        }
        if archived, let activeID, ids.contains(activeID), active?.archived == true { self.activeID = history.first?.id }
        scheduleSave()
    }

    /// Deletes all but the conversations Nook is still answering.
    func delete(_ ids: Set<UUID>) {
        conversations.removeAll { ids.contains($0.id) && !$0.busy }
        if let activeID, conversation(activeID) == nil { self.activeID = history.first?.id }
        scheduleSave()
    }

    // MARK: Messages

    func append(_ message: ChatMessage, to id: UUID? = nil) {
        let target = id ?? ensureActive()
        guard let index = index(of: target) else { return }
        // First user prompt sets conversation title.
        if message.role == .user, !conversations[index].messages.contains(where: { $0.role == .user }) {
            conversations[index].title = Conversation.title(from: message.text)
        }
        conversations[index].messages.append(message)
        // Trim oldest messages beyond limit.
        if conversations[index].messages.count > maxMessages {
            conversations[index].messages.removeFirst(conversations[index].messages.count - maxMessages)
        }
        touch(index)
    }

    func update(_ id: UUID, _ change: (inout ChatMessage) -> Void) {
        // Runs for every streamed chunk, and the streaming answer is the last message of its conversation: look there
        // first before searching every message of every conversation.
        let last = conversations.indices.first { conversations[$0].messages.last?.id == id }
        for index in last.map({ [$0] }) ?? Array(conversations.indices) {
            if let message = conversations[index].messages.lastIndex(where: { $0.id == id }) {
                change(&conversations[index].messages[message])
                conversations[index].messages[message].revision &+= 1
                let streaming = conversations[index].messages[message].streaming
                // While an answer streams in, only the message changes: the conversation's place in the list stays put,
                // and the list of Nooks is not re-sorted for every few words.
                if streaming { lastActivity = Date() } else { touch(index) }
                return
            }
        }
    }

    /// A new version of a mail replaces the draft that was still open: an earlier draft in the same conversation to the
    /// same recipients, or with the same subject, folds to one line (it can be reopened), so only the newest version is
    /// there to send and nothing has to be approved twice. Drafts of the same answer stay: one invite to Lisa and one to
    /// Bram are two mails, not two versions.
    func supersedeMails(by draft: MailDraft) {
        guard let index = conversations.firstIndex(where: { $0.messages.contains { $0.mails.contains { $0.id == draft.id } } }) else { return }
        for message in conversations[index].messages.indices {
            guard !conversations[index].messages[message].mails.contains(where: { $0.id == draft.id }) else { continue }
            var changed = false
            for mail in conversations[index].messages[message].mails.indices {
                let old = conversations[index].messages[message].mails[mail]
                guard old.id != draft.id, old.isOpen, old.isVersion(of: draft) else { continue }
                conversations[index].messages[message].mails[mail].state = .dismissed
                changed = true
            }
            if changed { conversations[index].messages[message].revision &+= 1 }
        }
    }

    func updateMail(_ mailID: UUID, _ change: (inout MailDraft) -> Void) {
        for index in conversations.indices {
            for message in conversations[index].messages.indices {
                if let mail = conversations[index].messages[message].mails.firstIndex(where: { $0.id == mailID }) {
                    change(&conversations[index].messages[message].mails[mail])
                    conversations[index].messages[message].revision &+= 1
                    touch(index)
                    return
                }
            }
        }
    }

    func setScope(_ scope: SourceScope, conversation id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].scope = scope
        UserDefaults.standard.setEncoded(scope, forKey: Self.lastScopeKey)
        scheduleSave()
    }

    /// The scope a new conversation starts with (`lastScope`), set without one open: a phone choosing sources for a
    /// chat it has not started yet.
    func setLastScope(_ scope: SourceScope) {
        UserDefaults.standard.setEncoded(scope, forKey: Self.lastScopeKey)
    }

    /// Last user prompt in conversation, for retry.
    func lastQuestion(in id: UUID) -> String? {
        conversation(id)?.messages.last(where: { $0.role == .user })?.text
    }

    func setBusy(_ value: Bool, conversation id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].busy = value
        touch(index)
    }

    // MARK: Queue

    /// Puts a question in line for after the answer that is running. False when the queue is full.
    @discardableResult
    func enqueue(_ text: String, images: [ImageAttachment] = [], conversation id: UUID) -> Bool {
        guard let index = index(of: id), let message = conversations[index].queue.enqueue(text) else { return false }
        if !images.isEmpty { conversations[index].queuedImages[message.id] = images }
        return true
    }

    func removeQueued(_ message: UUID, conversation id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].queue.remove(message)
        conversations[index].queuedImages[message] = nil
    }

    func moveQueued(_ message: UUID, toIndex: Int, conversation id: UUID) {
        guard let index = index(of: id) else { return }
        conversations[index].queue.move(message, toIndex: toIndex)
    }

    /// Takes the next question out of line (`message`: that one instead), or nil when there is none or the queue is held.
    func takeQueued(_ message: UUID? = nil, conversation id: UUID) -> (text: String, images: [ImageAttachment])? {
        guard let index = index(of: id) else { return nil }
        let text: String?
        let taken: UUID?
        if let message {
            text = conversations[index].queue.promoteToSteer(message)
            taken = message
            conversations[index].queue.resume()
        } else {
            let next = conversations[index].queue.next()
            text = next?.text
            taken = next?.id
        }
        guard let text, let taken else { return nil }
        let images = conversations[index].queuedImages.removeValue(forKey: taken) ?? []
        return (text, images)
    }

    /// After a stop or an error nothing goes out on its own; the line waits until you send one of its questions.
    func holdQueue(conversation id: UUID) {
        guard let index = index(of: id), !conversations[index].queue.isEmpty else { return }
        conversations[index].queue.hold()
    }

    /// Chat history turns formatted for model context, excluding current turn: the newest turns in full, older ones
    /// shortened, and what the user asked before that as a short recap, all within one budget (`ConversationWindow`).
    /// `hiding`: sources an external brain may not see; answers built from them are left out, with the question that led to them.
    func history(before id: UUID, limits: ConversationWindow.Limits = .standard, hiding hidden: Set<String> = []) -> [ChatTurn] {
        guard let conversation = conversations.first(where: { $0.messages.contains { $0.id == id } }) else { return [] }
        let earlier = Self.withoutPrivate(Array(conversation.messages.prefix { $0.id != id }), hiding: hidden)
        // The recap only needs the questions of a very long conversation, so its oldest answers are not even formatted.
        let turns: [ChatTurn] = earlier.suffix(200).compactMap { message in
            let text = message.isError ? "" : message.historyText
            guard !text.isEmpty else { return nil }
            return ChatTurn(fromUser: message.role == .user, text: text)
        }
        return ConversationWindow.fit(turns, limits: limits)
    }

    /// Drops the answers that were built from a hidden source and the question right before each of them.
    nonisolated static func withoutPrivate(_ messages: [ChatMessage], hiding hidden: Set<String>) -> [ChatMessage] {
        guard !hidden.isEmpty else { return messages }
        var kept: [ChatMessage] = []
        for message in messages {
            if message.role == .nook, message.used(anyOf: hidden) {
                if kept.last?.role == .user { kept.removeLast() }
                continue
            }
            kept.append(message)
        }
        return kept
    }

    // MARK: Internal

    private func index(of id: UUID) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func touch(_ index: Int, save: Bool = true) {
        conversations[index].updated = Date()
        lastActivity = Date()
        if save { scheduleSave() }
    }

    /// Too many conversations: the oldest are archived (still searchable), only a very old archive is cleared.
    private func trim() {
        for id in ConversationList.toArchive(conversations) {
            if let index = index(of: id) { conversations[index].archived = true }
        }
        let drop = Set(ConversationList.toDelete(conversations))
        conversations.removeAll { drop.contains($0.id) }
    }

    // MARK: Persistence

    private nonisolated static var fileURL: URL { NookPaths.supportDirectory.appendingPathComponent("nooks.json") }

    /// Debounces saves so bursts of edits coalesce into a single disk write.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }
            self.save()
        }
    }

    /// On quit: a save still waiting for its debounce is written now, and every queued write finishes before this returns,
    /// so the last edits are not lost when the process ends right after.
    func flush() {
        if let task = saveTask {
            task.cancel()
            saveTask = nil
            save()
        }
        Self.saveQueue.sync {}
    }

    private func save() {
        guard loaded else { return }
        let stored = StoredChats(
            active: activeID,
            conversations: conversations.filter { !$0.isEmpty }.map { StoredConversation($0) }
        )
        let url = Self.fileURL
        Self.saveQueue.async {
            guard let data = try? JSONEncoder().encode(stored) else { return }
            try? SafeStorage.write(data, to: url)
        }
    }

    /// Reads and decodes the file off the main thread (it can hold hundreds of conversations), so launching Nook does
    /// not wait for it. Conversations started in the meantime are kept next to the loaded ones.
    private func load() {
        let url = Self.fileURL
        Task.detached(priority: .userInitiated) { [weak self] in
            // Conversation by conversation, and an unreadable file is kept aside: the next save must never wipe your history.
            let stored = SafeStorage.load(StoredChats.self, from: url, skipped: { $0.skipped }).value
            await self?.finishLoading(stored)
        }
    }

    private func finishLoading(_ stored: StoredChats?) {
        loaded = true
        guard let stored else {
            if !conversations.isEmpty { scheduleSave() }
            return
        }
        let started = conversations
        let known = Set(started.map(\.id))
        let restored = stored.conversations.map { $0.restored() }.filter { !$0.isEmpty && !known.contains($0.id) }
        conversations = started + restored
        if activeID == nil {
            activeID = stored.active.flatMap { id in conversations.contains { $0.id == id } ? id : nil }
                ?? history.first?.id
        }
        if !started.isEmpty { scheduleSave() }
    }
}

// MARK: Disk Storage

/// Persisted conversation representation. A plan is kept with its steps and outcomes so it shows as a plan again,
/// but a restored plan never runs (`ChatMessage.planArchived`).
private struct StoredChats: Codable, Sendable {
    /// Format version, written since version 2. Files without it are version 1 and read the same way.
    var version: Int? = 2
    var active: UUID?
    var conversations: [StoredConversation]
    /// Conversations in the file that could not be read (kept in the backup copy).
    var skipped = 0

    init(active: UUID?, conversations: [StoredConversation]) {
        self.active = active
        self.conversations = conversations
    }

    private enum CodingKeys: String, CodingKey { case version, active, conversations }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version)
        active = try? container.decodeIfPresent(UUID.self, forKey: .active)
        let list = try container.decode(LossyArray<StoredConversation>.self, forKey: .conversations)
        conversations = list.elements
        skipped = list.skipped
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(2, forKey: .version)
        try container.encodeIfPresent(active, forKey: .active)
        try container.encode(conversations, forKey: .conversations)
    }
}

private struct StoredConversation: Codable, Sendable {
    var id: UUID
    var title: String
    var created: Date
    var updated: Date
    var unread: Bool
    var messages: [StoredMessage]
    /// Added later: optional to remain backwards compatible with older nooks.json.
    var scope: SourceScope?
    var pinned: Bool?
    var archived: Bool?
    var scheduledTask: UUID?

    @MainActor
    init(_ conversation: Conversation) {
        id = conversation.id
        title = conversation.title
        created = conversation.created
        updated = conversation.updated
        unread = conversation.unread
        messages = conversation.messages.compactMap { StoredMessage($0) }
        scope = conversation.scope == .automatic ? nil : conversation.scope
        pinned = conversation.pinned ? true : nil
        archived = conversation.archived ? true : nil
        scheduledTask = conversation.scheduledTaskID
    }

    func restored() -> Conversation {
        var conversation = Conversation(id: id, title: title, created: created, updated: updated)
        conversation.unread = unread
        conversation.scope = scope ?? .automatic
        conversation.pinned = pinned ?? false
        conversation.archived = archived ?? false
        conversation.scheduledTaskID = scheduledTask
        conversation.messages = messages.map { $0.restored() }
        return conversation
    }
}

private struct StoredMessage: Codable {
    var user: Bool
    var text: String
    var date: Date
    var isError: Bool
    var sources: [String]
    var charts: [StoredChart]
    var mails: [StoredMail]
    var offers: [String]
    // Added later: optional to remain backwards compatible with older nooks.json.
    var retrieval: [RetrievalStep]?
    var references: [SourceReference]?
    var contextSources: [String]?
    var scopeLabel: String?
    var notices: [String]?
    var plan: StoredPlan?
    var tasks: [RunTaskStep]?
    var privateBrief: String?
    var scheduled: Bool?

    @MainActor
    init?(_ message: ChatMessage) {
        let text = message.text
        plan = message.actions.isEmpty ? nil : StoredPlan(message)
        guard !text.isEmpty || plan != nil || !message.charts.isEmpty || !message.mails.isEmpty else { return nil }
        user = message.role == .user
        self.text = text
        date = message.date
        isError = message.isError
        sources = message.sources
        charts = message.charts.map(StoredChart.init)
        mails = message.mails.map(StoredMail.init)
        offers = message.offers
        retrieval = message.retrieval.isEmpty ? nil : message.retrieval
        references = message.references.isEmpty ? nil : message.references
        contextSources = message.contextSources.isEmpty ? nil : message.contextSources
        scopeLabel = message.scopeLabel.isEmpty ? nil : message.scopeLabel
        notices = message.notices.isEmpty ? nil : message.notices
        tasks = message.tasks.isEmpty ? nil : message.tasks
        privateBrief = message.privateBrief.isEmpty ? nil : message.privateBrief
        scheduled = message.scheduled ? true : nil
    }

    func restored() -> ChatMessage {
        var message = ChatMessage(role: user ? .user : .nook, text: text)
        message.date = date
        message.isError = isError
        message.sources = sources
        message.charts = charts.map { $0.restored() }
        message.mails = mails.map { $0.restored() }
        message.offers = offers
        message.retrieval = retrieval ?? []
        message.references = references ?? []
        message.contextSources = contextSources ?? []
        message.scopeLabel = scopeLabel ?? ""
        message.notices = notices ?? []
        message.tasks = tasks ?? []
        message.privateBrief = privateBrief ?? ""
        message.scheduled = scheduled ?? false
        if let plan {
            plan.restore(into: &message)
        } else if let legacy = StoredPlan.legacy(in: text) {
            // Saved before plans were stored as steps: the plan was written into the text as italic lines.
            message.text = legacy.text
            legacy.plan.restore(into: &message)
        }
        return message
    }
}

/// Saving and restoring a plan with its message; the stored form itself is in `Brain/PlanArchive.swift`.
extension StoredPlan {
    @MainActor
    init(_ message: ChatMessage) {
        let summaries = AppModel.shared.planSteps(message.actions).map(\.text)
        steps = message.actions.enumerated().map { index, action in
            var state = message.actionStates[safe: index] ?? .pending
            // Stopped mid-run (Nook quit): what happened is unknown, so it reads as not run rather than in progress.
            if state == .running || state == .approved { state = .pending }
            // Checked first: an input JSON cannot hold (a date, say) raises instead of throwing.
            let json = JSONSerialization.isValidJSONObject(action.input)
                ? (try? JSONSerialization.data(withJSONObject: action.input, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
                : nil
            return Step(tool: action.tool, summary: summaries[safe: index] ?? action.tool, input: json,
                        state: state, included: message.actionIncluded[safe: index] ?? true)
        }
        switch message.planState {
        case .pending, .running: outcome = "pending"; detail = nil
        case .done(let result): outcome = "done"; detail = result
        case .cancelled: outcome = "cancelled"; detail = nil
        case .failed(let error): outcome = "failed"; detail = error
        }
    }

    var planState: ChatMessage.PlanState {
        switch outcome {
        case "done": return .done(detail ?? "")
        case "cancelled": return .cancelled
        case "failed": return .failed(detail ?? "")
        default: return .pending
        }
    }

    func restore(into message: inout ChatMessage) {
        message.actions = steps.map { step in
            let input = step.input.flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return PlannedAction(tool: step.tool, input: input, summary: step.summary)
        }
        message.actionStates = steps.map(\.state)
        message.actionIncluded = steps.map(\.included)
        message.actionProblems = steps.map { _ in [] }
        message.planState = planState
        message.planArchived = true
    }
}

private struct StoredChart: Codable {
    struct Series: Codable {
        var name: String
        var labels: [String]
        var values: [Double]
    }

    var title: String
    var kind: String
    var unit: String
    var series: [Series]

    init(_ chart: ChatChart) {
        title = chart.title
        kind = chart.kind.rawValue
        unit = chart.unit
        series = chart.series.map { Series(name: $0.name, labels: $0.points.map(\.label), values: $0.points.map(\.value)) }
    }

    func restored() -> ChatChart {
        ChatChart(
            title: title,
            kind: ChatChart.Kind(rawValue: kind) ?? .bar,
            unit: unit,
            series: series.map { item in
                ChatChart.Series(name: item.name, points: zip(item.labels, item.values).map { ChatChart.Point(label: $0, value: $1) })
            }
        )
    }
}

private struct StoredMail: Codable {
    var to: String
    var cc: String
    var bcc: String?
    var subject: String
    var body: String
    var from: String?
    var replyTo: String?
    var state: String

    init(_ mail: MailDraft) {
        to = mail.to
        cc = mail.cc
        bcc = mail.bcc.isEmpty ? nil : mail.bcc
        subject = mail.subject
        body = mail.body
        from = mail.from.isEmpty ? nil : mail.from
        replyTo = mail.replyTo.isEmpty ? nil : mail.replyTo
        switch mail.state {
        case .sent: state = "sent"
        case .opened: state = "opened"
        case .dismissed: state = "dismissed"
        default: state = "draft"
        }
    }

    func restored() -> MailDraft {
        var mail = MailDraft(to: to, cc: cc, subject: subject, body: body, bcc: bcc ?? "", from: from ?? "")
        mail.replyTo = replyTo ?? ""
        switch state {
        case "sent": mail.state = .sent
        case "opened": mail.state = .opened
        case "dismissed": mail.state = .dismissed
        default: mail.state = .draft
        }
        return mail
    }
}

/// Associates tool outputs (charts, mail drafts) with the correct reply and conversation.
enum ReplyContext {
    @TaskLocal static var messageID: UUID?
    /// The pictures sent with the question being answered; the brain adds them to the last message.
    @TaskLocal static var images: [ImageAttachment] = []
    /// Lookups the caller already knows are the answer's material (a WhatsApp card's own chat): the run reads exactly
    /// these instead of searching, so an answer about one chat is never mixed with others.
    @TaskLocal static var focus: [Prefetch.Call] = []
    /// False for a prompt Nook wrote itself (a card's button): there is nothing the user said to reflect on.
    @TaskLocal static var reflects = true
    /// What Nook itself adds to this one question, never shown in the chat: how a Double Tap without a cursor in a text
    /// asked about the window in front (`DoubleTapLogic.windowNote`).
    @TaskLocal static var note = ""
    /// The question brings its own material (words selected in Nook, `SelectionAsk`): no screen and no dropped file go
    /// with it unless it asks about the screen itself.
    @TaskLocal static var selfContained = false
    /// The page the user asked about from Nook's browser extension, with its text as they see it
    /// (`BrowserExtensionPanel.Page`): it goes with the question like a dropped file, so Nook answers about the page at
    /// once instead of first reading it with a tool. Only when the conversation's sources allow the browser extension.
    @TaskLocal static var page: ScreenSnapshot?
    /// A question from the browser's side panel: its steps in that browser run live, one at a time, each result seen
    /// before the next (`BrowserTask`), as in Claude in Chrome, instead of becoming a plan to run on the Mac.
    @TaskLocal static var browserTask: BrowserTask?
    /// What the chosen brain found for a question both brains work on (`ScreenBrain.needsBoth`).
    @TaskLocal static var outside = ""
    /// The note the model on this Mac wrote for the chosen brain (`PrivateBrief`), and the mail addresses it read: those
    /// stay on this Mac and fill in a draft to a name.
    @TaskLocal static var brief = ""
    @TaskLocal static var briefAddresses: [String] = []
}
