import Foundation

/// A chat app Nook reads itself, history included, instead of waiting for its notifications: Messages from its database
/// on this Mac, Slack through its Web API with your token. What a bridge reads lands in the same `ChatInbox` as the
/// collected notifications (`ChatCaptureService` runs them), so a chat is one chat however it came in. Where the app
/// lets Nook, a bridge also writes in its chats: what each one can do is listed in `AppModel.chatAbilities`.
@MainActor
protocol ChatBridge: AnyObject {
    /// The app's source id (`MessagingApp.id`).
    var app: String { get }
    /// Whether it can read right now: the app's data is there, or a token is set.
    var isReady: Bool { get }
    /// Its last read worked, so the app's notifications only repeat what it reads.
    var isWorking: Bool { get }
    /// How long to wait between two reads.
    var interval: TimeInterval { get }
    /// The chats that changed since the last read (everything on the first), with their newest messages.
    func read() async throws -> [BridgedChat]
    /// What the capture service keeps its turns, reads and failures under: the app's id, unless two bridges read one
    /// app (WhatsApp on this Mac and WhatsApp through the linked phone), which then each have their own.
    var bridgeID: String { get }
    /// Reads also while collecting chats (Settings › Chats) is off: an app switched on on its own (WhatsApp through the
    /// linked phone, which has its own switch and needs no Full Disk Access).
    var alwaysOn: Bool { get }
    /// Reads a database on this Mac, not a service: a read that failed for a passing reason is tried again within
    /// seconds (`ChatBackoff`), not after a minute.
    var readsLocally: Bool { get }
    /// You are looking at the chat `name`: the files it still waits for go before those of other chats. For an app that
    /// fetches files in its own queue (Telegram), or one that reads a chat again only when it moved (Teams); every other
    /// bridge fetches them with the read a chat's opening asks for.
    func hurryFiles(name: String)
    /// Its app leaves a message deleted for everyone out of the history it gives (Slack, Telegram), instead of saying
    /// so: laying a page beside the archive (`ChatReconcile`) finds those deletions by what the page lacks.
    var historyOmitsDeleted: Bool { get }
    /// Its app's older messages can change (an edit, a deletion): walking a chat's history again goes all the way down.
    /// One whose old messages never change (Mail, Snapchat's website) is walked again only until a page brings nothing
    /// new, which closes what came in while Nook was not running.
    var historyChanges: Bool { get }
    /// Its app changes a message's text only by an edit but does not say it was edited (WhatsApp on this Mac keeps only
    /// the new text): a page that brings a known message with other words is an edit, and the old words are kept.
    var historyTextChangeIsEdit: Bool { get }
}

extension ChatBridge {
    func hurryFiles(name: String) {}
    var historyOmitsDeleted: Bool { false }
    var historyChanges: Bool { true }
    var historyTextChangeIsEdit: Bool { false }
    var bridgeID: String { app }
    var alwaysOn: Bool { false }
    var readsLocally: Bool { false }
}

/// A bridge that scrolls back in a chat, as far as its app keeps the history: the batch of messages older than the
/// oldest one Nook shows, each time you reach the top. No cap: every batch goes further back, until the chat's start.
@MainActor
protocol ChatHistoryBridge: ChatBridge {
    /// Whether the chat Nook shows as `name` is one this bridge read, so it can ask for older messages.
    func canLoadOlder(name: String) -> Bool
    /// The batch of messages of the chat `name` sent before `before` (the oldest one Nook shows, with its id in Nook
    /// when it came from this bridge), as a chat to merge, and whether the app has more before those.
    func older(name: String, before: Date, oldestID: String?) async throws -> (chat: BridgedChat?, hasMore: Bool)
}

/// A bridge whose chats its app knows by an id (`BridgedChat.chatID`), scrolling back in them by that id: WhatsApp
/// through the linked phone, whose gateway brings each older batch.
@MainActor
protocol ChatKeyedHistoryBridge: ChatBridge {
    /// Whether the chat with this id may have older messages in its app.
    func canLoadOlder(chatID: String) -> Bool
    /// The chat with its older messages, to merge, and whether the app has more before those.
    func older(chatID: String) async throws -> (chat: BridgedChat?, hasMore: Bool)
}

/// A bridge whose app says itself which chats got news (WhatsApp's linked phone, which knows what came in live and what
/// is a catch-up or history): those are told, instead of what the inbox makes of the read.
@MainActor
protocol ChatNewsBridge: ChatBridge {
    /// The chats (their ids in `ChatInbox`) with news since the last time, once.
    func takeNews() -> [String]
}

/// A bridge that searches its app's whole history, not only the newest messages the shared inbox keeps per chat
/// (`ChatInbox.keep`): Search everything (⌘K) asks every one of them, so a message from last month in a busy group is
/// found there as Nook's own `search_*` tools find it. One family, one shape: each app only translates its own search
/// into chats with their matching messages (`ChatHistorySearch`).
@MainActor
protocol ChatSearchBridge: ChatBridge, Sendable {
    /// Whether its app can be searched right now (signed in, its database there).
    var searchesHistory: Bool { get }
    /// The chats with messages that hold any of `words` (folded: lowercase, no accents), the newest `limit` per word,
    /// each chat as the bridge reads it (`BridgedChat`), so the inbox key and the message ids are the ones the Chats tab
    /// shows. Search everything decides which of them hold every word, over the whole chat.
    func searchHistory(_ words: [String], limit: Int) async throws -> [BridgedChat]
}

/// How many older messages one scroll back brings, for every bridge.
enum ChatHistory {
    static let step = 50
}

// MARK: Messages

/// iMessage and sms from Messages' own database (`~/Library/Messages/chat.db`), only on this Mac. Needs Full Disk
/// Access, as collecting notifications does. The first read brings the newest chats with their history, their answers
/// and tapbacks; after that only the messages and tapbacks that came in since, and every chat's unread count as Messages
/// keeps it. Sending goes through the Messages app itself (AppleScript, with your permission under Automation): text,
/// files, and a place or a contact as text. Messages lets no other app answer, react, edit or delete.
@MainActor
final class MessagesBridge: ChatHistoryBridge, ChatSearchBridge {
    let app = "messages"
    /// Often: a read first looks only at when the database changed, which costs nothing while it did not.
    let interval: TimeInterval = 2
    let readsLocally = true
    private(set) var isWorking = false
    /// What goes besides text: every file as itself (a sticker as its picture, a voice message as an audio file), a
    /// place or a contact as text. Messages has no polls another app can send.
    let sends = ChatOutgoing.Kind.everything

    /// Chats and messages per chat on the first read.
    private static let chats = 30
    private static let perChat = 30
    /// Only the newest messages are looked at: the database keeps the whole history and an old Mac has a lot of it.
    private static let window = 20_000

    private var path: String { AppDatabase.home + "/Library/Messages/chat.db" }
    private var lastRow: Int64?
    private var lastChange: Date?
    /// A query of the read going on found the database locked and read it without its write-ahead log
    /// (`AppDatabase.read`): the next turn reads again, also when the database did not change since.
    private var partial = false
    /// Every chat read so far by its id in the database, with its name in Nook, for the unread counts.
    private var names: [String: String] = [:]
    /// The group chats among them, and their people (you left out) once asked, as Messages lists them.
    private var groups: Set<String> = []
    private var members: [String: [String]] = [:]
    /// Each private chat's number or address in Messages (`chat_identifier`), by its row.
    private var identifiers: [String: String] = [:]
    /// Your own newest messages by row, with their chat: their ticks are read again each time, as they move.
    private var mine: [Int64: (chat: String, message: InboxMessage)] = [:]
    private static let tracked = 200
    /// Every chat's own id in Messages (`chat.guid`, "iMessage;-;+31…") by its id in the database, to send to it, and
    /// when it last had a message, so a person with an iMessage and an sms chat gets the newest one.
    private var guids: [String: String] = [:]
    private var active: [String: Date] = [:]
    /// The newest messages read so far by their guid in Messages, with their row and chat: a tapback that comes in
    /// later shows on them.
    private var seen: [String: (row: Int64, chat: String, message: InboxMessage)] = [:]
    private static let remembered = 1_000
    /// The newest row looked at for tapbacks on messages read earlier.
    private var lastTapback: Int64?
    /// Whether the database has `associated_message_emoji` (a tapback with any emoji); an older one does not.
    private var customTapbacks = true
    /// The newest edit or unsend looked at, on Messages' own clock, and whether the database keeps them at all
    /// (`date_edited`, `date_retracted`: a database from before messages could be edited does not).
    private var lastEdit: Int64?
    private var keepsEdits = true
    /// The same for the whole database, looked at every `fullEditSweep`: an edit or unsend of a message older than the
    /// `window` every read looks at still reaches Nook's archive, so scrolling back shows it edited or deleted.
    private var lastFullEdit: Int64?
    private var fullEditSweepAt: Date = .distantPast
    private static let fullEditSweep: TimeInterval = 300

    var isReady: Bool { FileManager.default.fileExists(atPath: path) }

    func canLoadOlder(name: String) -> Bool { isReady && !chatIDs(name).isEmpty }

    /// Every chat of Messages in the inbox: the chat's own id in Messages is looked up when you send, if Nook did not
    /// read it since it started (`resolve`).
    func canSend(name: String) -> Bool { isReady }

    /// Messages' own ids of the chats of `name`, the one with the newest message first.
    private func chatGUIDs(_ name: String) -> [String] {
        chatIDs(name).map(String.init)
            .sorted { (active[$0] ?? .distantPast) > (active[$1] ?? .distantPast) }
            .compactMap { guids[$0] }
    }

    /// The chats of `name` in the database: an iMessage and an sms conversation with one person are one chat in Nook.
    private func chatIDs(_ name: String) -> [Int] {
        let key = ChatInbox.key(app: app, chat: name)
        return names.filter { ChatInbox.key(app: app, chat: $0.value) == key }.keys.compactMap(Int.init)
    }

    /// Scrolling back: the database keeps the whole history, so every batch goes further back, past the window the
    /// live reads look at.
    func older(name: String, before: Date, oldestID: String?) async throws -> (chat: BridgedChat?, hasMore: Bool) {
        let ids = chatIDs(name)
        guard !ids.isEmpty else { return (nil, false) }
        let contacts = await ContactDirectory.names()
        // Messages counts in nanoseconds since 2001, an older database in seconds (as `AppData.appleDate` reads it).
        let limit = Int64(before.timeIntervalSinceReferenceDate * 1_000_000_000)
        let rows = try await query(Self.select + """
         WHERE cmj.chat_id IN (\(ids.sorted().map(String.init).joined(separator: ",")))
            AND COALESCE(m.associated_message_type, 0) = 0
            AND (CASE WHEN m.date > 100000000000 THEN m.date ELSE m.date * 1000000000 END) < \(limit)
         ORDER BY m.date DESC LIMIT \(ChatHistory.step + 1)
        """)
        let batch = Array(rows.prefix(ChatHistory.step))
        let files = try await attachments(batch)
        let extra = try await extras(batch, contacts: contacts)
        var messages: [InboxMessage] = []
        for row in batch {
            let id = NotificationRecord.integer(row["id"]) ?? 0
            guard let built = build(row, media: files[id], extras: extra, contacts: contacts) else { continue }
            remember(row, chat: built.message.chat, message: built.inbox)
            messages.append(built.inbox)
        }
        trimSeen()
        let more = rows.count > ChatHistory.step
        // A batch of nothing to show (only empty rows) is not the start: the next one goes on from its oldest row.
        if messages.isEmpty, more, let oldest = batch.last.map({ AppData.appleDate(AppData.number($0["date"]) ?? 0) }), oldest < before {
            return try await older(name: name, before: oldest, oldestID: nil)
        }
        let chat = messages.isEmpty ? nil : BridgedChat(app: app, name: name, messages: messages.sorted { $0.date < $1.date }, unread: nil)
        return (chat, more)
    }

    // MARK: Search everything

    var searchesHistory: Bool { isReady }

    /// The whole database, past the window the live reads look at: the text, and the body newer Messages keeps it in,
    /// as `search_messages` reads it. Read on the side: nothing the live reads keep changes.
    func searchHistory(_ words: [String], limit: Int) async throws -> [BridgedChat] {
        guard isReady, !words.isEmpty else { return [] }
        let contacts = await ContactDirectory.names()
        var found: [(chat: BridgedChat, messages: [InboxMessage])] = []
        for word in words {
            let rows = try await AppDatabase.read(path, Self.select + """
             WHERE COALESCE(m.associated_message_type, 0) = 0
                AND \(AppData.anyLike(["m.text", "CAST(m.attributedBody AS TEXT)"], [word]))
             ORDER BY m.date DESC LIMIT \(limit)
            """, app: "Messages").rows
            guard !rows.isEmpty else { continue }
            let unnamed = try await groupNames(rows, contacts: contacts)
            let extra = try await extras(rows, contacts: contacts)
            for row in rows {
                guard let built = build(row, media: nil, extras: extra, contacts: contacts),
                      ChatHistorySearch.matches(built.inbox, [word]) else { continue }
                let chat = built.message.chat
                let name = names[chat] ?? unnamed[chat] ?? built.message.chatName
                found.append((BridgedChat(app: app, name: name, messages: [], unread: nil), [built.inbox]))
            }
        }
        return ChatHistorySearch.chats(found)
    }

    func read() async throws -> [BridgedChat] {
        let change = [path, path + "-wal"]
            .compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }.max()
        if lastRow != nil, change != nil, change == lastChange { return [] }
        partial = false
        let contacts = await ContactDirectory.names()
        let recent = "m.ROWID > (SELECT COALESCE(MAX(ROWID), 0) - \(Self.window) FROM message)"
        let rows: [[String: Any]]
        if let lastRow {
            rows = try await query(Self.select + " WHERE m.ROWID > \(lastRow) AND COALESCE(m.associated_message_type, 0) = 0 ORDER BY m.ROWID")
        } else {
            rows = try await query("""
            SELECT * FROM (
                SELECT x.*, ROW_NUMBER() OVER (PARTITION BY x.chat ORDER BY x.date DESC) AS position FROM (
                    \(Self.select) WHERE \(recent) AND COALESCE(m.associated_message_type, 0) = 0
                        AND cmj.chat_id IN (
                            SELECT cmj.chat_id FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                            WHERE \(recent) GROUP BY cmj.chat_id ORDER BY MAX(m.date) DESC LIMIT \(Self.chats))
                ) x
            ) WHERE position <= \(Self.perChat)
            """)
        }
        var messages: [String: [InboxMessage]] = [:]
        var newest = lastRow ?? 0
        let (retapped, tapbackCursor) = try await tapped()
        var (changedRows, unsent, editCursor) = try await changed(since: recent, after: lastEdit)
        // Now and then the whole database (no index helps there, so not on every read).
        let sweepsAll = Date().timeIntervalSince(fullEditSweepAt) >= Self.fullEditSweep
        var fullCursor: Int64?
        if sweepsAll {
            let all = try await changed(since: "1 = 1", after: lastFullEdit)
            let known = Set(changedRows.compactMap { NotificationRecord.integer($0["id"]) })
            changedRows += all.rows.filter { NotificationRecord.integer($0["id"]).map { !known.contains($0) } ?? false }
            unsent.formUnion(all.unsent)
            fullCursor = all.cursor
        }
        let unnamed = try await groupNames(rows, contacts: contacts)
        let files = try await attachments(rows)
        let extra = try await extras(rows, contacts: contacts)
        for row in rows {
            let id = NotificationRecord.integer(row["id"]) ?? 0
            newest = max(newest, id)
            guard let built = build(row, media: files[id], extras: extra, contacts: contacts) else { continue }
            let message = built.message
            let inbox = built.inbox
            let chat = message.chat
            names[chat] = unnamed[chat] ?? names[chat] ?? message.chatName
            if (AppData.number(row["grp"]) ?? 0) != 0 { groups.insert(chat) } else { identifiers[chat] = AppData.string(row["identifier"]) }
            active[chat] = max(active[chat] ?? .distantPast, message.date)
            remember(row, chat: chat, message: inbox)
            if message.fromMe {
                // Only its ticks are brought again from here: its tapbacks come with `tapped()`.
                var tracked = inbox
                tracked.reactions = nil
                mine[id] = (chat, tracked)
            }
            messages[chat, default: []].append(inbox)
        }
        if mine.count > Self.tracked {
            for id in mine.keys.sorted().dropLast(Self.tracked) { mine[id] = nil }
        }
        // Tapbacks put on (or taken off) messages read earlier: the chat shows their emoji now.
        let others = retapped.subtracting(rows.map { AppData.string($0["guid"]) })
        if !others.isEmpty {
            let first = others.compactMap { seen[$0]?.row }.min() ?? 0
            let updated = try await reactions(on: others, after: first)
            for guid in others.sorted() {
                guard var known = seen[guid] else { continue }
                known.message.reactions = updated[guid] ?? []
                seen[guid] = known
                messages[known.chat, default: []].append(known.message)
            }
        }
        // Messages read earlier that were edited since (their new text) or unsent ("Undo Send"): the chat shows the new
        // text marked as edited, or the message as deleted, as for every app (`BridgedChat.deleted`).
        var dropped: [String: [String]] = [:]
        let readNow = Set(rows.compactMap { NotificationRecord.integer($0["id"]) })
        let edited = changedRows.filter { row in
            NotificationRecord.integer(row["id"]).map { !readNow.contains($0) } ?? false
        }
        if !edited.isEmpty {
            let changedFiles = try await attachments(edited)
            let changedExtras = try await extras(edited, contacts: contacts)
            let editedNames = try await groupNames(edited, contacts: contacts)
            for row in edited {
                guard let id = NotificationRecord.integer(row["id"]) else { continue }
                let chat = AppData.string(row["chat"])
                if names[chat] == nil {
                    // A chat no read since launch brought (it was quiet since): the chat as the inbox keeps it from before
                    // takes the change now, and one the inbox no longer holds the message of keeps it in the archive, so
                    // scrolling back shows it edited or deleted.
                    let built = build(row, media: changedFiles[id], extras: changedExtras, contacts: contacts)
                    guard let name = editedNames[chat] ?? built?.message.chatName, !name.isEmpty else { continue }
                    let key = ChatInbox.key(app: app, chat: name)
                    let message = "imessage-\(id)"
                    guard ChatCaptureService.shared.loadedInbox.threads[key]?.messages.contains(where: { $0.id == message }) == true else {
                        if unsent.contains(id) {
                            ChatCaptureService.shared.archiveChange(chat: key, message: message, deleted: true)
                        } else if let text = built?.inbox.text, !text.isEmpty {
                            ChatCaptureService.shared.archiveChange(chat: key, message: message, edited: text)
                        }
                        continue
                    }
                    names[chat] = name
                }
                if unsent.contains(id) {
                    dropped[chat, default: []].append("imessage-\(id)")
                    mine[id] = nil
                    seen[AppData.string(row["guid"])] = nil
                    continue
                }
                guard let built = build(row, media: changedFiles[id], extras: changedExtras, contacts: contacts) else { continue }
                remember(row, chat: chat, message: built.inbox)
                if built.message.fromMe, mine[id] != nil {
                    var tracked = built.inbox
                    tracked.reactions = nil
                    mine[id] = (chat, tracked)
                }
                messages[chat, default: []].append(built.inbox)
            }
        }
        trimSeen()
        // Your earlier messages whose ticks moved since (delivered, read): the chat shows them now.
        let fresh = Set(rows.compactMap { NotificationRecord.integer($0["id"]) })
        let earlier = mine.keys.filter { !fresh.contains($0) }
        if !earlier.isEmpty {
            for row in try await query("""
            SELECT ROWID AS id, is_sent AS sent, is_delivered AS delivered, COALESCE(date_read, 0) AS readat,
                   COALESCE(error, 0) AS error
            FROM message WHERE ROWID IN (\(earlier.sorted().map(String.init).joined(separator: ",")))
            """) {
                guard let id = NotificationRecord.integer(row["id"]), var known = mine[id] else { continue }
                let receipt = Self.receipt(row)
                guard receipt != known.message.receipt else { continue }
                known.message.receipt = receipt
                known.message.readers = Self.readers(row)
                mine[id] = known
                messages[known.chat, default: []].append(known.message)
            }
        }
        try await loadMembers(contacts: contacts)
        // Messages' own unread count of every chat Nook shows: reading it on the Mac or the phone clears it here too.
        let unreadRows = try await query("""
        SELECT cmj.chat_id AS chat, SUM(CASE WHEN m.is_from_me = 0 AND m.is_read = 0 THEN 1 ELSE 0 END) AS unread
        FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        WHERE \(recent) AND COALESCE(m.associated_message_type, 0) = 0 GROUP BY cmj.chat_id
        """)
        var unread: [String: Int] = [:]
        for row in unreadRows { unread[AppData.string(row["chat"])] = Int(AppData.number(row["unread"]) ?? 0) }

        // Both cursors move only now that the whole read worked: a query that fails halfway (a locked database) reads
        // the same messages and tapbacks again next time, instead of losing them.
        lastRow = newest
        lastTapback = tapbackCursor
        if let editCursor { lastEdit = editCursor }
        if sweepsAll {
            fullEditSweepAt = Date()
            if let fullCursor { lastFullEdit = fullCursor }
        }
        // A read without the write-ahead log may have missed the newest message: the next turn reads again.
        lastChange = partial ? nil : change
        isWorking = true
        // An iMessage and an sms conversation with the same person are one chat in Nook, with both their counts.
        var chats: [String: BridgedChat] = [:]
        for (chat, name) in names {
            var merged = chats[name] ?? BridgedChat(app: app, name: name, messages: [], unread: 0)
            merged.messages += messages[chat] ?? []
            merged.deleted += dropped[chat] ?? []
            merged.unread = (merged.unread ?? 0) + (unread[chat] ?? 0)
            if let people = members[chat], !people.isEmpty { merged.members = people }
            // A person's chat: the number or address it goes to, all Messages says of them.
            if let identifier = identifiers[chat].map(AppData.cleanHandle), !identifier.isEmpty {
                var profile = merged.profile ?? ChatProfile()
                if identifier.contains("@") { profile.email = identifier } else { profile.phone = identifier }
                merged.profile = profile
            }
            chats[name] = merged
        }
        return chats.values.map { chat in
            var chat = chat
            chat.messages.sort { $0.date < $1.date }
            return chat
        }
    }

    /// One row as a message in Nook, with its file, the message it answers and its tapbacks; nil for a row with nothing
    /// to show. A photo without a caption has no text to read: it is read as one with a placeholder, then left without.
    private func build(_ row: [String: Any], media: ChatMedia?, extras: Extras,
                       contacts: [String: String]) -> (message: AppData.Message, inbox: InboxMessage)? {
        var readable = row
        let id = NotificationRecord.integer(row["id"]) ?? 0
        // An unsent message ("Undo Send") has nothing left to read: it is read with a placeholder, then shown as deleted.
        let unsent = extras.unsent.contains(id)
        let membership = AppData.messagesMembership(row, contacts: contacts)
        let change = AppData.messagesGroupChange(row, contacts: contacts)
        if membership != nil || change != nil || ((media != nil || unsent) && AppData.messages([row], names: contacts).isEmpty) {
            readable["text"] = Self.placeholder
        }
        guard let message = AppData.messages([readable], names: contacts).first else { return nil }
        let group = (AppData.number(row["grp"]) ?? 0) != 0
        var inbox = InboxMessage(
            id: "imessage-\(id)", sender: message.fromMe || !group ? "" : message.sender,
            text: message.text == Self.placeholder ? "" : message.text, date: message.date, fromMe: message.fromMe, media: media)
        if membership != nil || change != nil {
            inbox.membership = membership
            inbox.groupChange = change
            inbox.sender = ""
            return (message, inbox)
        }
        if message.fromMe {
            inbox.receipt = Self.receipt(row)
            inbox.readers = Self.readers(row)
        }
        inbox.reactions = extras.reactions[AppData.string(row["guid"])]
        let origin = AppData.string(row["origin"])
        if !origin.isEmpty, origin != AppData.string(row["guid"]) { inbox.quote = extras.quotes[origin] }
        if unsent {
            inbox = inbox.withdrawn()
        } else if extras.edited.contains(id) {
            inbox.edited = true
        }
        return (message, inbox)
    }

    /// A message read, by its guid, for the tapbacks that come in later, and its chat's own id in Messages, to send to.
    private func remember(_ row: [String: Any], chat: String, message: InboxMessage) {
        let chatGUID = AppData.string(row["chatguid"])
        if !chatGUID.isEmpty { guids[chat] = chatGUID }
        let guid = AppData.string(row["guid"])
        guard !guid.isEmpty, let id = NotificationRecord.integer(row["id"]) else { return }
        seen[guid] = (id, chat, message)
    }

    /// Only the newest messages read are kept for their tapbacks.
    private func trimSeen() {
        guard seen.count > Self.remembered else { return }
        for (guid, _) in seen.sorted(by: { $0.value.row < $1.value.row }).prefix(seen.count - Self.remembered) { seen[guid] = nil }
    }

    /// What the messages of some rows answer (by the answered message's guid) and the emoji on them (by their own guid).
    private struct Extras {
        var quotes: [String: InboxQuote] = [:]
        var reactions: [String: [InboxReaction]] = [:]
        /// The rows changed after they were sent, and the rows unsent ("Undo Send").
        var edited: Set<Int64> = []
        var unsent: Set<Int64> = []
    }

    private func extras(_ rows: [[String: Any]], contacts: [String: String]) async throws -> Extras {
        guard !rows.isEmpty else { return Extras() }
        let own = Set(rows.map { AppData.string($0["guid"]) }.filter { !$0.isEmpty })
        let first = rows.compactMap { NotificationRecord.integer($0["id"]) }.min() ?? 0
        let origins = Set(rows.map { AppData.string($0["origin"]) }.filter { !$0.isEmpty })
        let emoji = try await reactions(on: own, after: first)
        let answered = try await quotes(origins, contacts: contacts)
        let changes = try await changes(rows)
        return Extras(quotes: answered, reactions: emoji, edited: changes.edited, unsent: changes.unsent)
    }

    /// Which of these rows were edited after they were sent, and which were unsent; nothing on a database from before
    /// messages could be edited (`keepsEdits`).
    private func changes(_ rows: [[String: Any]]) async throws -> (edited: Set<Int64>, unsent: Set<Int64>) {
        let ids = rows.compactMap { NotificationRecord.integer($0["id"]) }
        guard keepsEdits, !ids.isEmpty else { return ([], []) }
        do {
            let marks = try await query("""
            SELECT ROWID AS id, COALESCE(date_edited, 0) AS edited, COALESCE(date_retracted, 0) AS retracted FROM message
            WHERE ROWID IN (\(ids.sorted().map(String.init).joined(separator: ","))) AND (COALESCE(date_edited, 0) != 0 OR COALESCE(date_retracted, 0) != 0)
            """)
            var edited: Set<Int64> = []
            var unsent: Set<Int64> = []
            for mark in marks {
                guard let id = NotificationRecord.integer(mark["id"]) else { continue }
                if (AppData.number(mark["retracted"]) ?? 0) != 0 {
                    unsent.insert(id)
                } else if (AppData.number(mark["edited"]) ?? 0) != 0 {
                    edited.insert(id)
                }
            }
            return (edited, unsent)
        } catch where error.localizedDescription.contains("no such column") {
            keepsEdits = false
            return ([], [])
        }
    }

    /// The messages these answer, by their guid: their id in Nook, so the chat shows the one it has, with who wrote it
    /// and its text for when Nook does not have it.
    private func quotes(_ guids: Set<String>, contacts: [String: String]) async throws -> [String: InboxQuote] {
        guard !guids.isEmpty else { return [:] }
        let rows = try await query("""
        SELECT m.ROWID AS id, m.guid AS guid, m.is_from_me AS me, COALESCE(h.id, '') AS handle, m.date AS date,
               m.text AS text, hex(m.attributedBody) AS body
        FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE m.guid IN (\(guids.sorted().map(AppData.literal).joined(separator: ",")))
        """)
        var quotes: [String: InboxQuote] = [:]
        for row in rows {
            guard let id = NotificationRecord.integer(row["id"]) else { continue }
            let mine = (AppData.number(row["me"]) ?? 0) != 0
            let handle = AppData.cleanHandle(AppData.string(row["handle"]))
            quotes[AppData.string(row["guid"])] = InboxQuote(
                id: "imessage-\(id)", sender: mine ? "" : (contacts[AppData.key(handle)] ?? handle),
                text: AppData.messages([row], names: contacts).first?.text ?? "", mine: mine)
        }
        return quotes
    }

    /// The emoji on the messages `guids`, from all their tapbacks (each comes after its message, so after row `first`).
    /// Every message with a tapback is in the answer, with no emoji when all were taken back.
    private func reactions(on guids: Set<String>, after first: Int64) async throws -> [String: [InboxReaction]] {
        guard !guids.isEmpty else { return [:] }
        let pointers = guids.sorted().flatMap { AppData.Tapback.pointers(to: $0) }.map(AppData.literal).joined(separator: ",")
        let rows: [[String: Any]]
        do {
            rows = try await query("""
            SELECT m.associated_message_guid AS target, m.associated_message_type AS type,
                   \(customTapbacks ? "m.associated_message_emoji" : "NULL") AS emoji, m.is_from_me AS me,
                   COALESCE(h.id, '') AS sender
            FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.ROWID > \(first) AND m.associated_message_type BETWEEN 2000 AND 3999
                AND m.associated_message_guid IN (\(pointers))
            ORDER BY m.ROWID
            """)
        } catch where customTapbacks && error.localizedDescription.contains("no such column") {
            // A database from before any emoji could be a tapback: the classic six still show.
            customTapbacks = false
            return try await reactions(on: guids, after: first)
        }
        let tapbacks = rows.compactMap { tapback -> AppData.Tapback? in
            let mine = (AppData.number(tapback["me"]) ?? 0) != 0
            return AppData.Tapback(associated: AppData.string(tapback["target"]), type: Int(AppData.number(tapback["type"]) ?? 0),
                                   emoji: AppData.string(tapback["emoji"]), sender: mine ? "me" : AppData.string(tapback["sender"]),
                                   mine: mine)
        }
        // Who put each emoji there, by their name in Contacts (else their number or address).
        let contacts = await ContactDirectory.names()
        return AppData.Tapback.reactions(tapbacks) { handle in
            let clean = AppData.cleanHandle(handle)
            return clean.isEmpty ? nil : contacts[AppData.key(clean)] ?? clean
        }
    }

    /// The messages read earlier (by guid) that got a tapback, or lost one, since the last look, and where the next look
    /// starts (kept by `read` once all of it worked). The first read only marks where to look from: the tapbacks until
    /// then come with its own messages.
    /// The messages (in the window the reads look at, `recent`) edited or unsent since the last read, as full rows, with
    /// the unsent ones among them by row, and how far this read looked. The first read only notes where it starts.
    private func changed(since recent: String, after lastEdit: Int64?) async throws -> (rows: [[String: Any]], unsent: Set<Int64>, cursor: Int64?) {
        guard keepsEdits else { return ([], [], nil) }
        let stamp = "MAX(COALESCE(m.date_edited, 0), COALESCE(m.date_retracted, 0))"
        do {
            guard let lastEdit else {
                let top = try await query("SELECT COALESCE(MAX(\(stamp)), 0) AS top FROM message m")
                return ([], [], top.first.flatMap { NotificationRecord.integer($0["top"]) } ?? 0)
            }
            let marks = try await query("""
            SELECT m.ROWID AS id, \(stamp) AS changed, COALESCE(m.date_retracted, 0) AS retracted FROM message m
            WHERE \(recent) AND COALESCE(m.associated_message_type, 0) = 0 AND \(stamp) > \(lastEdit)
            """)
            guard !marks.isEmpty else { return ([], [], lastEdit) }
            let cursor = marks.compactMap { NotificationRecord.integer($0["changed"]) }.max() ?? lastEdit
            let unsent = Set(marks.filter { (AppData.number($0["retracted"]) ?? 0) != 0 }.compactMap { NotificationRecord.integer($0["id"]) })
            let ids = marks.compactMap { NotificationRecord.integer($0["id"]) }.sorted().map(String.init).joined(separator: ",")
            return (try await query(Self.select + " WHERE m.ROWID IN (\(ids))"), unsent, cursor)
        } catch where error.localizedDescription.contains("no such column") {
            // A database from before messages could be edited or unsent: nothing changes after it is read.
            keepsEdits = false
            return ([], [], nil)
        }
    }

    private func tapped() async throws -> (targets: Set<String>, cursor: Int64) {
        guard let lastTapback else {
            let top = try await query("SELECT COALESCE(MAX(ROWID), 0) AS top FROM message")
            return ([], top.first.flatMap { NotificationRecord.integer($0["top"]) } ?? 0)
        }
        let rows = try await query("""
        SELECT ROWID AS id, associated_message_guid AS target FROM message
        WHERE ROWID > \(lastTapback) AND associated_message_type BETWEEN 2000 AND 3999 ORDER BY ROWID
        """)
        let cursor = rows.compactMap { NotificationRecord.integer($0["id"]) }.max() ?? lastTapback
        return (Set(rows.compactMap { AppData.Tapback.target(AppData.string($0["target"])) }.filter { seen[$0] != nil }), cursor)
    }

    // MARK: Sending

    /// Your text to the chat `name`, through the Messages app.
    func send(text: String, to name: String) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NookError(tr("whatsapp.reply.empty")) }
        try await deliver([.text(text)], to: name)
    }

    /// A file (with its caption after it, as Messages shows one), or a poll, a place or a contact card as text: Messages
    /// has no polls another app can send.
    func send(_ outgoing: ChatOutgoing, to name: String) async throws {
        switch outgoing {
        case .file(let file):
            guard FileManager.default.isReadableFile(atPath: file.path) else { throw NookError(tr("chat.compose.notAFile", file.name)) }
            let path = await Task.detached(priority: .userInitiated) { MessagesBridge.readable(file) }.value
            var items: [AppData.MessagesSend.Item] = [.file(path)]
            let caption = file.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty { items.append(.text(caption)) }
            try await deliver(items, to: name)
        case .poll, .location, .contact:
            try await deliver([.text(outgoing.text)], to: name)
        }
    }

    /// Runs the script that sends `items` (`AppData.MessagesSend`), away from the main thread: the first time macOS asks
    /// whether Nook may control Messages, and Messages may need a moment to start.
    private func deliver(_ items: [AppData.MessagesSend.Item], to name: String) async throws {
        var chats = chatGUIDs(name)
        if chats.isEmpty { chats = try await resolve(name) }
        guard !chats.isEmpty else { throw NookError(tr("chat.messages.notFound", name)) }
        let script = AppData.MessagesSend.script(items, chats: chats)
        let result = await Task.detached(priority: .userInitiated) { SystemControl.appleScriptResult(script, timeout: 30) }.value
        guard result.text != AppData.MessagesSend.done else { return }
        // -1743: not allowed under Automation; -1728: Messages knows none of the chat's ids. AppleScript's own sentence
        // says which, in the Mac's language.
        if result.errorNumber == -1743 { throw NookError(tr("chat.messages.automation"), kind: .config) }
        let reason = result.errorNumber == -1728 ? nil : result.errorMessage
        throw NookError([tr("chat.compose.notSent"), reason].compactMap { $0 }.joined(separator: " "))
    }

    /// Messages' own ids of the chat Nook shows as `name`, looked up in the database when Nook did not read it since it
    /// started (an older chat, or one collected from notifications): by the messages Nook keeps of it, else as a group
    /// with that name, else as the person of that name in Contacts (or that number or address itself). The newest
    /// first; what is found is kept, so the chat's next read and send know it.
    private func resolve(_ name: String) async throws -> [String] {
        var found: [(chat: String, guid: String)] = []
        let rows = ChatCaptureService.shared.loadedInbox.threads[ChatInbox.key(app: app, chat: name)]?.messages
            .compactMap { $0.id.hasPrefix("imessage-") ? Int64($0.id.dropFirst("imessage-".count)) : nil } ?? []
        if !rows.isEmpty {
            for row in try await query("""
            SELECT DISTINCT c.ROWID AS chat, c.guid AS guid FROM chat_message_join cmj JOIN chat c ON c.ROWID = cmj.chat_id
            WHERE cmj.message_id IN (\(rows.suffix(50).map(String.init).joined(separator: ",")))
            """) {
                found.append((AppData.string(row["chat"]), AppData.string(row["guid"])))
            }
        }
        if found.isEmpty {
            for row in try await query("SELECT ROWID AS chat, guid FROM chat WHERE display_name = \(AppData.literal(name))") {
                found.append((AppData.string(row["chat"]), AppData.string(row["guid"])))
            }
        }
        if found.isEmpty {
            let fold = ChatText.fold
            var keys = Set((await ContactDirectory.entries()).filter { fold($0.name) == fold(name) }.flatMap(\.handles).map(AppData.key))
            keys.insert(AppData.key(name))
            keys.remove("")
            // Chats with one person (style 45): the person's handle as Messages keeps it ("+316…", an address).
            for row in try await query("""
            SELECT c.ROWID AS chat, c.guid AS guid, h.id AS handle FROM chat c
            JOIN chat_handle_join chj ON chj.chat_id = c.ROWID JOIN handle h ON h.ROWID = chj.handle_id WHERE c.style = 45
            """) where keys.contains(AppData.key(AppData.string(row["handle"]))) {
                found.append((AppData.string(row["chat"]), AppData.string(row["guid"])))
            }
        }
        found.removeAll { $0.chat.isEmpty || $0.guid.isEmpty }
        guard !found.isEmpty else { return [] }
        // The chat with the newest message first, as `chatGUIDs` orders them.
        let last = try await query("""
        SELECT cmj.chat_id AS chat, MAX(m.date) AS last FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
        WHERE cmj.chat_id IN (\(Set(found.map(\.chat)).sorted().joined(separator: ","))) GROUP BY cmj.chat_id
        """)
        for row in last {
            active[AppData.string(row["chat"])] = AppData.appleDate(AppData.number(row["last"]) ?? 0)
        }
        for chat in found {
            guids[chat.chat] = chat.guid
            if names[chat.chat] == nil { names[chat.chat] = name }
        }
        return chatGUIDs(name)
    }

    /// Where Messages may read a file to send from. Messages sends only files it may read itself: one in Nook's
    /// temporary folder (where a converted file or a recording lands) goes out as "Not Delivered". So each file is
    /// copied into a folder of Nook's own under Messages' attachments (`~/Library/Messages/Attachments/Nook`, which
    /// the same Full Disk Access lets Nook write), and copies older than a day are cleared then. The original is used
    /// when copying fails.
    private nonisolated static func readable(_ file: ChatAttachment) -> String {
        let manager = FileManager.default
        let folder = URL(fileURLWithPath: AppDatabase.home + "/Library/Messages/Attachments/Nook", isDirectory: true)
        let old = Date().addingTimeInterval(-86_400)
        let copies = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in copies {
            let changed = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let changed, changed < old { try? manager.removeItem(at: dir) }
        }
        let safe = file.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
        let copy = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safe.isEmpty ? file.url.lastPathComponent : String(safe.suffix(120)))
        do {
            try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: file.url, to: copy)
            return copy.path
        } catch {
            return file.path
        }
    }

    /// A group without a name of its own is called after its people, as Messages does ("Anna, Jan, Lisa"), instead of
    /// every such group becoming one chat.
    private func groupNames(_ rows: [[String: Any]], contacts: [String: String]) async throws -> [String: String] {
        let chats = Set(rows.filter { row in
            (AppData.number(row["grp"]) ?? 0) != 0 && AppData.string(row["chatname"]).hasPrefix("chat")
                && names[AppData.string(row["chat"])] == nil
        }.compactMap { Int(AppData.string($0["chat"])) })
        guard !chats.isEmpty else { return [:] }
        let people = try await query("""
        SELECT chj.chat_id AS chat, h.id AS handle FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
        WHERE chj.chat_id IN (\(chats.sorted().map(String.init).joined(separator: ",")))
        """)
        var handles: [String: [String]] = [:]
        for row in people {
            let handle = AppData.cleanHandle(AppData.string(row["handle"]))
            handles[AppData.string(row["chat"]), default: []].append(contacts[AppData.key(handle)] ?? handle)
        }
        return handles.mapValues { $0.sorted().joined(separator: ", ") }
    }

    /// The text a message with only a file is read with, so it is not skipped as empty.
    private static let placeholder = "\u{1}"

    /// How far your message got, from its row (`sent`, `delivered`, `readat`, `error`). Read is the date they read it,
    /// which Messages only has when they share read receipts; `is_read` is about your own reading.
    private static func receipt(_ row: [String: Any]) -> ChatReceipt {
        ChatReceipts.messages(sent: (AppData.number(row["sent"]) ?? 0) != 0,
                              delivered: (AppData.number(row["delivered"]) ?? 0) != 0,
                              read: (AppData.number(row["readat"]) ?? 0) > 0,
                              failed: (AppData.number(row["error"]) ?? 0) != 0)
    }

    /// When they read your message, from its row (`readat`), for the message's info in a private chat: one reader
    /// without a name, as the chat already has it. Nil while it is not read (or they do not share read receipts).
    private static func readers(_ row: [String: Any]) -> [ChatReader]? {
        let read = AppData.number(row["readat"]) ?? 0
        guard read > 0 else { return nil }
        return [ChatReader(name: "", receipt: .read, date: AppData.appleDate(read))]
    }

    /// The people of the group chats not asked yet, by their name in Contacts (else their number or address).
    private func loadMembers(contacts: [String: String]) async throws {
        let asked = groups.filter { members[$0] == nil }.compactMap(Int.init)
        guard !asked.isEmpty else { return }
        let people = try await query("""
        SELECT chj.chat_id AS chat, h.id AS handle FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
        WHERE chj.chat_id IN (\(asked.sorted().map(String.init).joined(separator: ",")))
        """)
        var found: [String: Set<String>] = [:]
        for row in people {
            let handle = AppData.cleanHandle(AppData.string(row["handle"]))
            guard !handle.isEmpty else { continue }
            found[AppData.string(row["chat"]), default: []].insert(contacts[AppData.key(handle)] ?? handle)
        }
        for id in asked.map(String.init) {
            members[id] = (found[id] ?? []).sorted()
        }
    }

    /// The first file of each of these messages, where Messages keeps it on this Mac (`~/Library/Messages/Attachments`):
    /// a photo, a sticker, a GIF, a video or an audio message, shown as itself.
    private func attachments(_ rows: [[String: Any]]) async throws -> [Int64: ChatMedia] {
        let ids = rows.compactMap { NotificationRecord.integer($0["id"]) }
        guard !ids.isEmpty else { return [:] }
        let found: [[String: Any]]
        do {
            found = try await query("""
            SELECT maj.message_id AS id, a.filename AS file, a.mime_type AS type, a.transfer_name AS name,
                   COALESCE(a.is_sticker, 0) AS sticker, a.uti AS uti
            FROM message_attachment_join maj JOIN attachment a ON a.ROWID = maj.attachment_id
            WHERE maj.message_id IN (\(ids.map(String.init).joined(separator: ","))) ORDER BY maj.attachment_id
            """)
        } catch where error.localizedDescription.contains("no such") {
            // An older Messages database without these columns: the messages still come, without their files.
            return [:]
        }
        var media: [Int64: ChatMedia] = [:]
        for row in found {
            guard let id = NotificationRecord.integer(row["id"]), media[id] == nil else { continue }
            var path = AppData.string(row["file"])
            if path.hasPrefix("~") { path = AppDatabase.home + path.dropFirst() }
            let name = AppData.string(row["name"])
            let uti = AppData.string(row["uti"])
            var kind = ChatMedia.kind(mimeType: AppData.string(row["type"]), name: name.isEmpty ? path : name,
                                      sticker: (AppData.number(row["sticker"]) ?? 0) != 0)
            // An audio message recorded in Messages is a .caf file.
            if kind == .audio, uti == "com.apple.coreaudio-format" { kind = .voice }
            media[id] = ChatMedia(kind: kind, name: name.isEmpty ? nil : name, path: path.isEmpty ? nil : path)
        }
        return media
    }

    private static let select = """
    SELECT m.ROWID AS id, cmj.chat_id AS chat, COALESCE(NULLIF(c.display_name, ''), c.chat_identifier, '') AS chatname,
           COALESCE(h.id, '') AS handle, m.is_from_me AS me, m.date AS date, m.text AS text, hex(m.attributedBody) AS body,
           CASE WHEN c.style = 43 THEN 1 ELSE 0 END AS grp, m.is_sent AS sent, m.is_delivered AS delivered,
           COALESCE(m.date_read, 0) AS readat, COALESCE(m.error, 0) AS error, COALESCE(m.guid, '') AS guid,
           COALESCE(m.thread_originator_guid, '') AS origin, COALESCE(c.guid, '') AS chatguid,
           COALESCE(m.item_type, 0) AS itemtype, COALESCE(m.group_action_type, 0) AS groupaction, COALESCE(o.id, '') AS other,
           COALESCE(m.group_title, '') AS grouptitle, COALESCE(c.chat_identifier, '') AS identifier
    FROM message m
    JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
    JOIN chat c ON c.ROWID = cmj.chat_id
    LEFT JOIN handle h ON h.ROWID = m.handle_id
    LEFT JOIN handle o ON o.ROWID = m.other_handle
    """

    private func query(_ sql: String) async throws -> [[String: Any]] {
        do {
            let read = try await AppDatabase.read(path, sql, app: "Messages")
            if !read.complete { partial = true }
            return read.rows
        } catch {
            isWorking = false
            throw error
        }
    }
}

// MARK: WhatsApp Desktop

/// WhatsApp from the WhatsApp app's own database on this Mac (`ChatStorage.sqlite`), read-only, for when no phone is
/// linked through a gateway: then the linked phone brings WhatsApp live and this bridge stays out of the way. Needs
/// Full Disk Access. The first read brings the newest chats with their history, after that only what is new, with
/// WhatsApp's own unread counts.
@MainActor
final class WhatsAppDesktopBridge: ChatHistoryBridge, ChatSearchBridge {
    let app = "whatsapp"
    /// Often: a read first looks only at when the database changed, which costs nothing while it did not.
    let interval: TimeInterval = 2
    let readsLocally = true
    private(set) var isWorking = false
    /// The database keeps only an edited message's new text, nothing that says it was edited.
    var historyTextChangeIsEdit: Bool { true }

    private static let chats = 30
    private static let perChat = 30
    private static var path: String {
        AppDatabase.home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
    }

    private var lastRow: Int64?
    private var lastChange: Date?
    /// A query of the read going on read the database without its write-ahead log (see `MessagesBridge.partial`).
    private var partial = false
    /// New rows that had nothing to show yet, with when Nook first saw them: WhatsApp writes a message's row before its
    /// text is decrypted, and fills it in a moment later. They are read again until they say something, so a message
    /// shows as soon as it is there, not only when its chat is opened. Given up after `waitingFor`.
    private var waiting: [Int64: Date] = [:]
    private static let waitingFor: TimeInterval = 600
    /// Every chat read so far by its row, with its name in Nook, for the unread counts.
    private var names: [String: String] = [:]
    /// Whether the group member table can be joined (it is not in every version of the app).
    private var members = true
    /// Whether the media table can be joined, for the photos, stickers, videos and voice messages the app keeps.
    private var mediaItems = true
    /// The group chats read so far, and their people (you left out) once asked.
    private var groups: Set<String> = []
    private var groupPeople: [String: [String]] = [:]
    /// What the app keeps about each chat besides its people (a group's admins, maker and date; a person's own name,
    /// number and whether you blocked them), by the chat's row, once read.
    private var profiles: [String: ChatProfile] = [:]
    /// Your own newest messages by row, with their chat: their ticks are read again each time, as they move.
    private var mine: [Int64: (chat: String, message: InboxMessage)] = [:]
    private static let tracked = 200
    /// The newest messages read, by row, with their chat, as the chat shows them, their type and how often WhatsApp
    /// saved their row (`Z_OPT`, nil until looked at). A row saved again with other words was edited (the database
    /// keeps nothing else that says so), or deleted for everyone: the chat shows it so, the old words kept.
    private var recent: [Int64: Recent] = [:]
    private struct Recent {
        var chat: String
        var message: InboxMessage
        var type: Int
        var saves: Int64?
    }
    private static let watched = 500
    /// Where the app keeps the files of its chats; a media item's path is relative to it.
    private static var mediaRoot: String {
        AppDatabase.home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/"
    }

    var isReady: Bool {
        // WhatsApp linked through the chat helper brings it live, with its whole history.
        !WhatsAppAccounts.shared.isConnected && !ChatHelper.linked(app) && FileManager.default.fileExists(atPath: Self.path)
    }

    func read() async throws -> [BridgedChat] {
        guard isReady else { isWorking = false; return [] }
        let change = [Self.path, Self.path + "-wal"]
            .compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }.max()
        if lastRow != nil, change != nil, change == lastChange { return [] }
        partial = false
        let contacts = await ContactDirectory.names()
        // Private chats (0) and groups (1); not broadcast lists or status updates.
        let kinds = "s.ZSESSIONTYPE IN (0, 1)"
        var rows: [[String: Any]]
        if let lastRow {
            rows = try await select("WHERE m.Z_PK > \(lastRow) AND \(kinds) ORDER BY m.Z_PK")
            waiting = waiting.filter { Date().timeIntervalSince($0.value) < Self.waitingFor }
            if !waiting.isEmpty {
                let ids = waiting.keys.sorted().map(String.init).joined(separator: ",")
                rows = try await select("WHERE m.Z_PK IN (\(ids)) AND \(kinds) ORDER BY m.Z_PK") + rows
            }
        } else {
            rows = try await select("""
            WHERE \(kinds) AND m.ZCHATSESSION IN (
                SELECT s.Z_PK FROM ZWACHATSESSION s WHERE \(kinds) ORDER BY s.ZLASTMESSAGEDATE DESC LIMIT \(Self.chats))
            """, window: Self.perChat)
        }
        var messages: [String: [InboxMessage]] = [:]
        var newest = lastRow ?? 0
        for row in rows {
            let id = NotificationRecord.integer(row["id"]) ?? 0
            newest = max(newest, id)
            let chat = AppData.string(row["chat"])
            let group = (AppData.number(row["kind"]) ?? 0) == 1
            var name = AppData.string(row["chatname"])
            if name.isEmpty { name = contacts[AppData.key(AppData.string(row["jid"]))] ?? WAJID.displayNumber(AppData.string(row["jid"])) }
            names[chat] = name
            if group { groups.insert(chat) }
            guard let message = Self.message(row, contacts: contacts) else {
                // Read again at the next look, until WhatsApp filled it in (see `waiting`); a group's notice is complete.
                let notice = Int(AppData.number(row["type"]) ?? 0) == Self.groupEventType
                if lastRow != nil, !notice, waiting[id] == nil, waiting.count < 200 { waiting[id] = Date() }
                continue
            }
            waiting[id] = nil
            if message.isMine { self.mine[id] = (chat, message) }
            recent[id] = Recent(chat: chat, message: message, type: Int(AppData.number(row["type"]) ?? 0), saves: recent[id]?.saves)
            messages[chat, default: []].append(message)
        }
        if recent.count > Self.watched {
            for id in recent.keys.sorted().dropLast(Self.watched) { recent[id] = nil }
        }
        if self.mine.count > Self.tracked {
            for id in self.mine.keys.sorted().dropLast(Self.tracked) { self.mine[id] = nil }
        }
        // Your earlier messages whose ticks moved since (delivered, read): the chat shows them now.
        let fresh = Set(rows.compactMap { NotificationRecord.integer($0["id"]) })
        let earlier = self.mine.keys.filter { !fresh.contains($0) }
        if !earlier.isEmpty {
            for row in try await query("""
            SELECT Z_PK AS id, COALESCE(ZMESSAGESTATUS, 0) AS status FROM ZWAMESSAGE
            WHERE Z_PK IN (\(earlier.sorted().map(String.init).joined(separator: ",")))
            """) {
                guard let id = NotificationRecord.integer(row["id"]), var known = self.mine[id],
                      let receipt = ChatReceipts.whatsAppDesktop(status: Int(AppData.number(row["status"]) ?? 0)),
                      receipt != known.message.receipt else { continue }
                known.message.receipt = receipt
                self.mine[id] = known
                messages[known.chat, default: []].append(known.message)
            }
        }
        // Messages edited or deleted since they were read: as they are now, in place of what this read had of them.
        for (chat, changed) in try await changedRecent(contacts: contacts) {
            messages[chat, default: []].removeAll { $0.id == changed.id }
            messages[chat, default: []].append(changed)
            if let row = self.mine.first(where: { $0.value.message.id == changed.id })?.key { self.mine[row]?.message = changed }
        }
        await loadPeople(contacts: contacts)
        await loadPersons()
        let known = names.keys.compactMap(Int.init).map(String.init).joined(separator: ",")
        var unread: [String: Int] = [:]
        if !known.isEmpty {
            for row in try await query("SELECT Z_PK AS chat, ZUNREADCOUNT AS unread FROM ZWACHATSESSION WHERE Z_PK IN (\(known))") {
                unread[AppData.string(row["chat"])] = max(0, Int(AppData.number(row["unread"]) ?? 0))
            }
        }
        lastRow = newest
        // A read without the write-ahead log may have missed the newest message: the next turn reads again.
        lastChange = partial ? nil : change
        isWorking = true
        return names.map { chat, name in
            let people = groupPeople[chat] ?? []
            var bridged = BridgedChat(app: app, name: name, messages: (messages[chat] ?? []).sorted { $0.date < $1.date },
                                      unread: unread[chat] ?? 0, members: people.isEmpty ? nil : people)
            bridged.profile = profiles[chat]
            return bridged
        }
    }

    /// The newest messages whose row WhatsApp saved again since the last look, as they are now, when their words
    /// changed (an edit: marked so) or they were deleted for everyone.
    private func changedRecent(contacts: [String: String]) async throws -> [(chat: String, message: InboxMessage)] {
        guard !recent.isEmpty else { return [] }
        let ids = recent.keys.sorted().map(String.init).joined(separator: ",")
        var again: [Int64] = []
        for row in try await query("SELECT Z_PK AS id, Z_OPT AS saves FROM ZWAMESSAGE WHERE Z_PK IN (\(ids))") {
            guard let id = NotificationRecord.integer(row["id"]), let saves = NotificationRecord.integer(row["saves"]) else { continue }
            if let before = recent[id]?.saves, before != saves { again.append(id) }
            recent[id]?.saves = saves
        }
        guard !again.isEmpty else { return [] }
        var changed: [(chat: String, message: InboxMessage)] = []
        for row in try await select("WHERE m.Z_PK IN (\(again.map(String.init).joined(separator: ","))) ORDER BY m.Z_PK") {
            guard let id = NotificationRecord.integer(row["id"]), let known = recent[id],
                  var message = Self.message(row, contacts: contacts) else { continue }
            let type = Int(AppData.number(row["type"]) ?? 0)
            if Self.isEdit(from: known.message, type: known.type, to: message, type: type) || known.message.isEdited {
                message.edited = true
            }
            recent[id] = Recent(chat: known.chat, message: message, type: type, saves: known.saves)
            guard message.text != known.message.text || message.isDeleted != known.message.isDeleted else { continue }
            changed.append((known.chat, message))
        }
        return changed
    }

    /// A text message (type 0) whose words changed: an edit. Not a row WhatsApp filled in after it showed its type's
    /// word, nor one deleted since.
    static func isEdit(from old: InboxMessage, type oldType: Int, to new: InboxMessage, type newType: Int) -> Bool {
        oldType == 0 && newType == 0 && !old.text.isEmpty && !new.text.isEmpty && old.text != new.text && !new.isDeleted
    }

    /// A row as the chat shows it; nil for one with nothing to show.
    private static func message(_ row: [String: Any], contacts: [String: String]) -> InboxMessage? {
        let id = NotificationRecord.integer(row["id"]) ?? 0
        let group = (AppData.number(row["kind"]) ?? 0) == 1
        let mine = (AppData.number(row["me"]) ?? 0) != 0
        if Int(AppData.number(row["type"]) ?? 0) == groupEventType {
            // A group's notice: who came in or went as a line in the chat. Its other notices (a new name, a new
            // picture) keep only an id or a name in their text, which would read as a message: they are left out.
            let date = AppData.appleDate(AppData.number(row["date"]) ?? 0)
            if let change = AppData.whatsAppGroupChange(row, contacts: contacts) {
                return .notice(id: "wadesktop-\(id)", date: date, groupChange: change)
            }
            guard let change = AppData.whatsAppMembership(row, contacts: contacts) else { return nil }
            return .notice(id: "wadesktop-\(id)", date: date, membership: change)
        }
        var text = AppData.string(row["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if ChatFormat.isBlank(text) { text = "" }
        let media = Self.media(row)
        let type = Int(AppData.number(row["type"]) ?? 0)
        // A poll shows as one, its question its text; its options and votes stay in the app.
        let poll = type == Self.pollType
            ? ChatPoll(question: text.isEmpty ? tr("chat.poll.title") : text, options: [], unknownCounts: true) : nil
        if poll != nil { text = "" }
        // Deleted for everyone: WhatsApp keeps its row as a message of its own type, with nothing of what it said.
        let deleted = type == Self.deletedType
        if text.isEmpty, media == nil, poll == nil { text = Self.label(type) }
        guard !text.isEmpty || media != nil || poll != nil || deleted else { return nil }
        var sender = ""
        if group, !mine {
            sender = AppData.string(row["sender"])
            if sender.isEmpty { sender = contacts[AppData.key(AppData.string(row["member"]))] ?? "" }
        }
        var message = InboxMessage(
            id: "wadesktop-\(id)", sender: sender, text: text,
            date: AppData.appleDate(AppData.number(row["date"]) ?? 0), fromMe: mine, media: media, poll: poll)
        if mine { message.receipt = ChatReceipts.whatsAppDesktop(status: Int(AppData.number(row["status"]) ?? 0)) }
        return deleted ? message.withdrawn() : message
    }

    func canLoadOlder(name: String) -> Bool { isReady && !sessions(name).isEmpty }

    /// The app's chats Nook shows as `name`.
    private func sessions(_ name: String) -> [Int] {
        let key = ChatInbox.key(app: app, chat: name)
        return names.filter { ChatInbox.key(app: app, chat: $0.value) == key }.keys.compactMap(Int.init)
    }

    /// Scrolling back: the app keeps what the phone synced to it, and every batch goes further back in that.
    func older(name: String, before: Date, oldestID: String?) async throws -> (chat: BridgedChat?, hasMore: Bool) {
        let ids = sessions(name)
        guard isReady, !ids.isEmpty else { return (nil, false) }
        let contacts = await ContactDirectory.names()
        let rows = try await select("""
        WHERE m.ZCHATSESSION IN (\(ids.sorted().map(String.init).joined(separator: ",")))
            AND m.ZMESSAGEDATE < \(before.timeIntervalSinceReferenceDate)
        ORDER BY m.ZMESSAGEDATE DESC LIMIT \(ChatHistory.step + 1)
        """)
        let more = rows.count > ChatHistory.step
        let batch = Array(rows.prefix(ChatHistory.step))
        let messages = batch.compactMap { Self.message($0, contacts: contacts) }
        // A batch of nothing to show is not the start: the next one goes on from its oldest row.
        if messages.isEmpty, more, let oldest = batch.last.map({ AppData.appleDate(AppData.number($0["date"]) ?? 0) }), oldest < before {
            return try await older(name: name, before: oldest, oldestID: nil)
        }
        let people = ids.flatMap { groupPeople[String($0)] ?? [] }
        let chat = messages.isEmpty ? nil : BridgedChat(app: app, name: name, messages: messages.sorted { $0.date < $1.date },
                                                        unread: nil, members: people.isEmpty ? nil : people)
        return (chat, more)
    }

    // MARK: Search everything

    /// The app's database is searched also while a linked phone brings WhatsApp live: it keeps what the phone synced to
    /// it, and `ChatCaptureService.shownThread` finds the linked phone's chat of the same name for it.
    var searchesHistory: Bool { isReady }

    /// Everything the phone synced to this Mac, as `search_whatsapp` reads it, private chats and groups.
    func searchHistory(_ words: [String], limit: Int) async throws -> [BridgedChat] {
        guard isReady, !words.isEmpty else { return [] }
        let contacts = await ContactDirectory.names()
        var found: [(chat: BridgedChat, messages: [InboxMessage])] = []
        for word in words {
            let rows = try await select("""
            WHERE s.ZSESSIONTYPE IN (0, 1) AND m.ZTEXT IS NOT NULL AND \(AppData.anyLike(["m.ZTEXT"], [word]))
            ORDER BY m.ZMESSAGEDATE DESC LIMIT \(limit)
            """)
            for row in rows {
                guard let message = Self.message(row, contacts: contacts), ChatHistorySearch.matches(message, [word]) else { continue }
                let chat = AppData.string(row["chat"])
                var name = names[chat] ?? AppData.string(row["chatname"])
                if name.isEmpty { name = contacts[AppData.key(AppData.string(row["jid"]))] ?? WAJID.displayNumber(AppData.string(row["jid"])) }
                found.append((BridgedChat(app: app, name: name, messages: [], unread: nil), [message]))
            }
        }
        return ChatHistorySearch.chats(found)
    }

    /// The people of the group chats not asked yet (`ZWAGROUPMEMBER`, the ones still in it), by their name in WhatsApp,
    /// else in Contacts, else their number. Without that table (an older app) groups list nobody.
    private func loadPeople(contacts: [String: String]) async {
        let asked = groups.filter { groupPeople[$0] == nil }.compactMap(Int.init)
        guard members, !asked.isEmpty else { return }
        let rows: [[String: Any]]
        do {
            rows = try await query("""
            SELECT ZCHATSESSION AS chat, COALESCE(ZCONTACTNAME, '') AS name, COALESCE(ZMEMBERJID, '') AS jid,
                   COALESCE(ZISADMIN, 0) AS admin
            FROM ZWAGROUPMEMBER WHERE ZCHATSESSION IN (\(asked.sorted().map(String.init).joined(separator: ","))) AND COALESCE(ZISACTIVE, 1) = 1
            """)
        } catch {
            for id in asked.map(String.init) { groupPeople[id] = [] }
            return
        }
        // The name each member gave themselves, for those neither the app nor Contacts names.
        let jids = Set(rows.map { AppData.string($0["jid"]) }.filter { !$0.isEmpty })
        let own = (try? await pushNames(jids)) ?? [:]
        var found: [String: Set<String>] = [:]
        var admins: [String: Set<String>] = [:]
        for row in rows {
            let jid = AppData.string(row["jid"])
            var name = AppData.string(row["name"])
            if name.isEmpty { name = contacts[AppData.key(jid)] ?? own[jid] ?? WAJID.displayNumber(jid) }
            guard !name.isEmpty else { continue }
            let chat = AppData.string(row["chat"])
            found[chat, default: []].insert(name)
            if (AppData.number(row["admin"]) ?? 0) != 0 { admins[chat, default: []].insert(name) }
        }
        for id in asked.map(String.init) { groupPeople[id] = (found[id] ?? []).sorted() }
        // When the group was made and by whom (`ZWAGROUPINFO`); WhatsApp keeps no description on this Mac.
        let made = (try? await query("""
            SELECT i.ZCHATSESSION AS chat, COALESCE(i.ZCREATIONDATE, 0) AS created, COALESCE(i.ZCREATORJID, '') AS creator
            FROM ZWAGROUPINFO i WHERE i.ZCHATSESSION IN (\(asked.sorted().map(String.init).joined(separator: ",")))
            """)) ?? []
        let creators = (try? await pushNames(Set(made.map { AppData.string($0["creator"]) }.filter { !$0.isEmpty }))) ?? [:]
        var byChat: [String: [String: Any]] = [:]
        for row in made { byChat[AppData.string(row["chat"])] = row }
        for id in asked.map(String.init) {
            var profile = ChatProfile()
            if let list = admins[id] { profile.admins = list.sorted() } else if found[id] != nil { profile.admins = [] }
            if let row = byChat[id] {
                let created = AppData.number(row["created"]) ?? 0
                if created > 0 { profile.created = AppData.appleDate(created) }
                let creator = AppData.string(row["creator"])
                if !creator.isEmpty { profile.createdBy = contacts[AppData.key(creator)] ?? creators[creator] ?? WAJID.displayNumber(creator) }
            }
            if !profile.isEmpty { profiles[id] = profile }
        }
    }

    /// The names people gave themselves (`ZWAPROFILEPUSHNAME`), by their JID.
    private func pushNames(_ jids: Set<String>) async throws -> [String: String] {
        guard !jids.isEmpty else { return [:] }
        let rows = try await query("""
        SELECT ZJID AS jid, COALESCE(ZPUSHNAME, '') AS name FROM ZWAPROFILEPUSHNAME
        WHERE ZJID IN (\(jids.sorted().map(AppData.literal).joined(separator: ",")))
        """)
        var names: [String: String] = [:]
        for row in rows where !AppData.string(row["name"]).isEmpty { names[AppData.string(row["jid"])] = AppData.string(row["name"]) }
        return names
    }

    /// What the app keeps about the person of each private chat read so far: their number, the name they gave
    /// themselves and whether you blocked them (`ZWABLACKLISTITEM`).
    private func loadPersons() async {
        let asked = names.keys.filter { !groups.contains($0) && profiles[$0] == nil }.compactMap(Int.init)
        guard !asked.isEmpty else { return }
        guard let rows = try? await query("""
            SELECT Z_PK AS chat, COALESCE(ZCONTACTJID, '') AS jid FROM ZWACHATSESSION
            WHERE Z_PK IN (\(asked.sorted().map(String.init).joined(separator: ",")))
            """) else { return }
        let jids = Set(rows.map { AppData.string($0["jid"]) }.filter { !$0.isEmpty })
        let own = (try? await pushNames(jids)) ?? [:]
        let blocked = Set(((try? await query("SELECT COALESCE(ZJID, '') AS jid FROM ZWABLACKLISTITEM")) ?? []).map { AppData.string($0["jid"]) })
        for row in rows {
            let chat = AppData.string(row["chat"])
            let jid = AppData.string(row["jid"])
            var profile = ChatProfile()
            if jid.hasSuffix("@s.whatsapp.net") { profile.phone = WAJID.displayNumber(jid) }
            if let name = own[jid], name != names[chat] { profile.ownName = name }
            if blocked.contains(jid) { profile.blocked = true }
            profiles[chat] = profile
        }
    }

    /// The file of a photo, video, voice message, sticker or document, where the app keeps it on this Mac.
    private static func media(_ row: [String: Any]) -> ChatMedia? {
        let file = AppData.string(row["file"])
        guard !file.isEmpty, !file.contains("..") else { return nil }
        let type = Int(AppData.number(row["type"]) ?? 0)
        guard [1, 2, 3, 8, 15].contains(type) else { return nil }
        var kind = ChatMedia.kind(mimeType: nil, name: file, sticker: type == 15, voice: type == 3)
        if type == 8 { kind = .file }
        let title = AppData.string(row["title"])
        let seconds = AppData.number(row["seconds"]) ?? 0
        return ChatMedia(kind: kind, name: type == 8 && !title.isEmpty ? title : nil, path: mediaRoot + file,
                         seconds: seconds > 0 ? seconds : nil)
    }

    /// The messages with their chat; `window` keeps only the newest of each chat. Without the group member table (or
    /// the media table) the same query runs again without the senders' names (or the files).
    private func select(_ filter: String, window: Int? = nil) async throws -> [[String: Any]] {
        func sql(_ members: Bool, _ media: Bool) -> String {
            let base = """
            SELECT m.Z_PK AS id, m.ZCHATSESSION AS chat, COALESCE(s.ZPARTNERNAME, '') AS chatname,
                   COALESCE(s.ZCONTACTJID, '') AS jid, s.ZSESSIONTYPE AS kind, m.ZISFROMME AS me, m.ZMESSAGEDATE AS date,
                   m.ZTEXT AS text, m.ZMESSAGETYPE AS type, COALESCE(m.ZMESSAGESTATUS, 0) AS status,
                   \(members ? "COALESCE(g.ZCONTACTNAME, '') AS sender, COALESCE(g.ZMEMBERJID, '') AS member" : "'' AS sender, '' AS member"),
                   \(members ? Self.eventColumns : "0 AS event, '' AS membername, '' AS targetname"),
                   \(media ? "COALESCE(mi.ZMEDIALOCALPATH, '') AS file, COALESCE(mi.ZMOVIEDURATION, 0) AS seconds, COALESCE(mi.ZTITLE, '') AS title" : "'' AS file, 0 AS seconds, '' AS title")
            FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
            \(members ? "LEFT JOIN ZWAGROUPMEMBER g ON g.Z_PK = m.ZGROUPMEMBER" : "")
            \(media ? "LEFT JOIN ZWAMEDIAITEM mi ON mi.Z_PK = m.ZMEDIAITEM" : "")
            \(filter)
            """
            guard let window else { return base }
            return "SELECT * FROM (SELECT x.*, ROW_NUMBER() OVER (PARTITION BY x.chat ORDER BY x.date DESC) AS position FROM (\(base)) x) WHERE position <= \(window)"
        }
        if mediaItems {
            do {
                return try await query(sql(members, true))
            } catch where error.localizedDescription.contains("no such") {
                mediaItems = false
            }
        }
        if members {
            do {
                return try await query(sql(true, false))
            } catch where error.localizedDescription.contains("no such") {
                members = false
            }
        }
        return try await query(sql(false, false))
    }

    /// A group's change in who is in it (`ZGROUPEVENTTYPE`), with the names WhatsApp keeps for who did it and for whom
    /// (`ZWAPROFILEPUSHNAME`, the name they gave themselves): only read with the group member table.
    private static let eventColumns = """
    CASE WHEN m.ZMESSAGETYPE = 6 THEN COALESCE(m.ZGROUPEVENTTYPE, 0) ELSE 0 END AS event,
    CASE WHEN m.ZMESSAGETYPE = 6 THEN COALESCE((SELECT p.ZPUSHNAME FROM ZWAPROFILEPUSHNAME p WHERE p.ZJID = g.ZMEMBERJID LIMIT 1), '') ELSE '' END AS membername,
    CASE WHEN m.ZMESSAGETYPE = 6 THEN COALESCE((SELECT p.ZPUSHNAME FROM ZWAPROFILEPUSHNAME p WHERE p.ZJID = m.ZTEXT LIMIT 1), '') ELSE '' END AS targetname
    """

    /// WhatsApp's message type of a group's notice (someone added, a new name, a new picture…).
    private static let groupEventType = AppData.whatsAppGroupEventType

    /// WhatsApp's message type of a poll.
    private static let pollType = 46
    /// A message deleted for everyone ("This message was deleted").
    private static let deletedType = 14

    /// What a message without text holds, by WhatsApp's message type.
    private static func label(_ type: Int) -> String {
        switch type {
        case 1: return tr("whatsapp.file.photo")
        case 2: return tr("whatsapp.file.video")
        case 3: return tr("whatsapp.file.voice")
        case 8: return tr("whatsapp.file.document")
        case 15: return "🙂"
        case 5: return "📍"
        case 4: return "👤"
        default: return ""
        }
    }

    private func query(_ sql: String) async throws -> [[String: Any]] {
        do {
            let read = try await AppDatabase.read(Self.path, sql, app: "WhatsApp")
            if !read.complete { partial = true }
            return read.rows
        } catch {
            isWorking = false
            throw error
        }
    }
}

// MARK: Nook's chat helper

/// Every app linked through Nook's own chat helper (`ChatHelper`: Telegram, Signal, Messenger, Instagram, X, LinkedIn,
/// Slack), each chat under its own app, through the helper's local API on this Mac with the token Nook makes at each
/// start. Nothing leaves the Mac: the API is on 127.0.0.1. An app Nook reads with a bridge of its own is left to that
/// bridge.
@MainActor
final class ChatServiceBridge: ObservableObject, ChatBridge {
    let app = "service"
    /// While the live line is open a read only catches what it may have missed; without it, every ten seconds.
    var interval: TimeInterval { live.isLive ? 120 : 10 }
    private(set) var isWorking = false
    /// A chat changed and is read now (the live line said so): its turn comes at once.
    var onChange: () -> Void = {}
    /// The apps whose chats it brought in: their notifications only repeat it.
    private(set) var covered: Set<String> = []
    /// An app another bridge already reads.
    var skips: (String) -> Bool = { _ in false }

    /// The chat service Nook reads: its own helper.
    static var base: URL { ChatHelper.base }
    /// The newest chats of each linked app the list brings (`perApp`): a quiet app (LinkedIn) keeps its chats in Nook
    /// however busy another one (WhatsApp) is.
    private static let chatCount = 40
    private static let history = 30

    /// The newest activity per chat at the last read: only chats that moved are read again.
    private var seen: [String: Date] = [:]
    /// Chats told to have changed (the live line, something Nook did in them) that were not read since: read at the next
    /// turn even when their newest activity looks the same. Kept apart from `seen`, so a change told while a read is
    /// under way is not lost when that read ends (Instagram tells of the message a moment after the chat moved).
    private var stale: Set<String> = []
    /// How often in a row a chat was read before its newest message was there (see `ChatServiceData.isBehind`).
    private var behind: [String: Int] = [:]
    /// Each chat's unread count as last passed on: a chat read on your phone (or in the app) changes only this, not its
    /// newest message, and still goes to the inbox at once, so it is read in Nook too.
    private var reportedUnread: [String: Int] = [:]
    /// Each chat's picture as last passed on (its address at the helper): a changed photo goes to the inbox without a
    /// new message too.
    private var reportedPicture: [String: String] = [:]
    /// Whether each chat was muted in its app as last passed on: a mute changes only this, and still goes to the inbox
    /// at once, so Nook's notice rules follow it (`InboxThread.mutedInApp`).
    private var reportedMuted: [String: Bool] = [:]
    private static let behindRetries = 3
    /// Files the helper downloaded for Nook, by their `mxc://` address.
    private var downloaded: [String: String] = [:]
    /// The helper's id of every chat it brought in, by its app and its name in Nook: where what you send from Nook goes.
    private var chatIDs: [String: String] = [:]
    /// Messages (by their id at the helper) the live line said changed, per chat: read again by their ids when the
    /// newest messages of the chat do not hold them (an edit of an old message).
    private var staleMessages: [String: Set<String>] = [:]
    /// Every chat the helper listed since it started, by its id, as it last listed it: a chat that dropped out of the
    /// newest the list brings can still be read when the live line says it changed.
    private var earlier: [String: ChatServiceData.Chat] = [:]
    /// Every chat at the last read by its id, for what can be done in it (pinned, muted, editing…).
    @Published private(set) var chats: [String: ChatServiceData.Chat] = [:]
    /// The live line is open: changes come in the moment they happen (Settings › Connections shows it).
    @Published private(set) var isLive = false
    private let live = ChatLiveStream()

    /// The helper's own token, made at its start; nil while it does not run.
    static var token: String? { ChatHelper.shared.isRunning ? ChatHelper.shared.token : nil }

    init() {
        live.onChange = { [weak self] chat, message in
            guard let self else { return }
            self.stale.insert(chat)
            if let message { self.staleMessages[chat, default: []].insert(message) }
            self.onChange()
        }
        live.onLive = { [weak self] live in if self?.isLive != live { self?.isLive = live } }
        // Who types where: the chat as the Chats tab knows it, by its app and its name; in a private chat without a name.
        live.onTyping = { [weak self] id, person, name, kind, seconds in
            guard let chat = self?.chats[id] else { return }
            let key = ChatInbox.key(app: chat.app, chat: chat.title)
            if seconds > 0 {
                ChatTypingCenter.shared.typing(chat: key, person: person, name: chat.isGroup ? name : "", kind: kind,
                                               seconds: min(seconds, ChatTypingState.hold))
            } else {
                ChatTypingCenter.shared.stopped(chat: key, person: person)
            }
        }
        // An account connected, reconnects or lost its sign-in: Settings › Chats shows it now, not at its next read.
        live.onAccounts = { Task { await ChatLinker.shared.refresh() } }
        // What changed while the line was down is not told: every chat is read again.
        live.onDrop = { [weak self] in
            self?.seen = [:]
            self?.onChange()
        }
    }

    /// Closes the live line (Nook stops reading chats).
    func stop() {
        live.disconnect()
    }

    /// Once something was linked through the helper (it then starts at the first read).
    var isReady: Bool {
        ChatHelper.isBuilt && FileManager.default.fileExists(atPath: ChatHelper.dataDirectory.path)
    }

    func reset() {
        seen = [:]
        stale = []
        staleMessages = [:]
        earlier = [:]
        behind = [:]
        reportedUnread = [:]
        reportedPicture = [:]
        reportedMuted = [:]
        covered = []
        isWorking = false
    }

    private static func path(_ chat: String) -> String { "/v1/chats/" + ChatJSON.segment(chat) }

    func read() async throws -> [BridgedChat] {
        if ChatHelper.isBuilt, isReady, !ChatHelper.shared.isRunning { await ChatHelper.shared.start() }
        guard isReady, let token = Self.token else {
            isWorking = false
            live.disconnect()
            return []
        }
        var socket = URLComponents(url: Self.base.appendingPathComponent("v1/ws"), resolvingAgainstBaseURL: false)
        socket?.scheme = "ws"
        if !live.isConnecting, let url = socket?.url { live.connect(url, token: token) }
        if ChatLinker.shared.networks.isEmpty { await ChatLinker.shared.refresh() }
        do {
            var listed = ChatServiceData.chats(try await get("/v1/chats", ["limit": String(Self.chatCount), "perApp": "1"], token: token))
                .filter { !skips($0.app) }
            // What Beeper had set for these chats (pinned, muted, archived), once, when someone moved over from it.
            let archived = await BeeperImporter.shared.apply(to: listed, in: self)
            if !archived.isEmpty { listed.removeAll { archived.contains($0.id) } }
            let byID = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if byID != chats { chats = byID }
            var result: [BridgedChat] = []
            for chat in listed where !(stale.contains(chat.id) || (chat.last.map({ seen[chat.id] != $0 }) ?? (seen[chat.id] == nil))) {
                // Nothing new in it, but read (or marked unread) somewhere else since, or with another picture: only
                // its count and its picture go.
                let reread = reportedUnread[chat.id].map { $0 != chat.unread } ?? false
                let repictured = reportedPicture[chat.id] != nil && chat.picture != nil && reportedPicture[chat.id] != chat.picture
                let remuted = reportedMuted[chat.id].map { $0 != chat.isMuted } ?? false
                guard reread || repictured || remuted else { continue }
                reportedUnread[chat.id] = chat.unread
                reportedMuted[chat.id] = chat.isMuted
                var picture: String?
                if repictured {
                    picture = await local(chat.picture, token: token)
                    if picture != nil { reportedPicture[chat.id] = chat.picture }
                }
                let account = chat.account ?? ChatLinker.shared.accountName(for: chat.app)
                var bridged = BridgedChat(app: chat.app, name: chat.title, messages: [], unread: reread ? chat.unread : nil,
                                          avatar: picture, account: account)
                bridged.profile = chat.profile
                bridged.mutedInApp = chat.isMuted
                result.append(bridged)
            }
            // The chats read before one that fails are already marked seen: their messages must still go to the inbox, or
            // they never come again. The failed one stays stale and is read again at the next tick.
            var failure: Error?
            // The chats told to have changed first (a chat you just opened is one): they are asked first and show first.
            let moved = listed.filter { chat in
                stale.contains(chat.id) || (chat.last.map { seen[chat.id] != $0 } ?? (seen[chat.id] == nil))
            }
            // A chat past the newest the list brings that the live line told changed (an edit, a deletion, an emoji, a
            // read in an older chat): read by what the helper last said of it, so the change is not dropped.
            for chat in listed { earlier[chat.id] = chat }
            let listedIDs = Set(listed.map(\.id))
            let older = stale.filter { !listedIDs.contains($0) }.compactMap { earlier[$0] }
                .filter { !skips($0.app) }
            let due = moved.filter { stale.contains($0.id) } + older + moved.filter { !stale.contains($0.id) }
            // Before the read: a change told while it runs marks the chat again, for the next turn.
            var taken: [String: Set<String>] = [:]
            for chat in due {
                stale.remove(chat.id)
                taken[chat.id] = staleMessages.removeValue(forKey: chat.id)
            }
            let changedMessages = taken
            // Every chat's messages, files and picture are asked side by side (`ChatParallel`); what Nook remembers of
            // them is written below, one chat after another, as the answers come in their order.
            let answers = await ChatParallel.map(due) { [self] chat -> Result<ServiceRead, Error> in
                do {
                    var answer = try await get(Self.path(chat.id) + "/messages", ["limit": String(Self.history)], token: token)
                    // A message the live line said changed that is older than the newest ones: asked by its id, and laid
                    // beside them, so its edit, deletion or emoji shows.
                    let have = Set(ChatServiceData.itemIDs(answer))
                    let missing = (changedMessages[chat.id] ?? []).subtracting(have)
                    if !missing.isEmpty, let again = try? await get(Self.path(chat.id) + "/messages",
                                                                    ["ids": missing.sorted().joined(separator: ",")], token: token) {
                        answer = ChatServiceData.adding(again, to: answer)
                    }
                    let messages = await withFiles(ChatServiceData.messages(answer, chat: chat), token: token)
                    let deleted = ChatServiceData.deleted(answer, chat: chat)
                    let shows = !messages.isEmpty || !deleted.isEmpty
                    return .success(ServiceRead(messages: messages, deleted: deleted,
                                                picture: shows ? await local(chat.picture, token: token) : nil,
                                                faces: await faces(of: messages, in: chat, token: token)))
                } catch {
                    return .failure(error)
                }
            }
            for (chat, answer) in zip(due, answers) {
                let read: ServiceRead
                switch answer {
                case .success(let value)?:
                    read = value
                case .failure(let error)?:
                    stale.insert(chat.id)
                    failure = error
                    continue
                case nil:
                    stale.insert(chat.id)
                    continue
                }
                let messages = read.messages
                let deleted = read.deleted
                // The chat moved to a message the answer does not hold yet (the app tells of a chat a moment before its
                // message is there): read it again at the next turns, a few times, instead of waiting for the chat to
                // move once more. Its row would show an older message than the chat until then.
                if ChatServiceData.isBehind(messages, chat: chat), (behind[chat.id] ?? 0) < Self.behindRetries {
                    behind[chat.id, default: 0] += 1
                    stale.insert(chat.id)
                    onChange()
                } else {
                    behind[chat.id] = nil
                }
                seen[chat.id] = chat.last ?? .distantPast
                if listedIDs.contains(chat.id) {
                    reportedUnread[chat.id] = chat.unread
                    reportedMuted[chat.id] = chat.isMuted
                }
                covered.insert(chat.app)
                // Two chats of one name in one row (Instagram keeps two threads with some people): answers go to the
                // one that moved last, whichever was read last.
                let shownAs = chat.app + "|" + chat.title
                if ChatServiceData.isNewest(chat, than: chatIDs[shownAs].flatMap { chats[$0] }) { chatIDs[shownAs] = chat.id }
                guard !messages.isEmpty || !deleted.isEmpty else { continue }
                let picture = read.picture
                if picture != nil { reportedPicture[chat.id] = chat.picture }
                let account = chat.account ?? ChatLinker.shared.accountName(for: chat.app)
                // A chat read by what the helper said of it earlier: its count and mute from then may be old.
                let current = listedIDs.contains(chat.id)
                var bridged = BridgedChat(app: chat.app, name: chat.title, messages: messages, unread: current ? chat.unread : nil,
                                          avatar: picture, members: chat.members.isEmpty ? nil : chat.members, deleted: deleted,
                                          account: account)
                bridged.profile = chat.profile
                if current { bridged.mutedInApp = chat.isMuted }
                if !read.faces.isEmpty { bridged.faces = read.faces }
                result.append(bridged)
            }
            if let failure {
                if result.isEmpty { throw failure }
                onChange()
            }
            isWorking = true
            return result
        } catch {
            isWorking = false
            throw error
        }
    }

    /// What the helper answered for one chat that moved: its newest messages with their files, the messages deleted from
    /// it, and its picture on this Mac.
    private struct ServiceRead {
        var messages: [InboxMessage]
        var deleted: [String]
        var picture: String?
        /// The pictures of who wrote `messages` in a group, by their id (`BridgedChat.faces`).
        var faces: [String: String] = [:]
    }

    /// The pictures on this Mac of the people who wrote these messages in a group, by their id: the helper downloads
    /// each once (`local`).
    private func faces(of messages: [InboxMessage], in chat: ChatServiceData.Chat, token: String) async -> [String: String] {
        guard chat.isGroup, !chat.pictures.isEmpty else { return [:] }
        var faces: [String: String] = [:]
        for id in Set(messages.compactMap(\.senderID)) {
            if let path = await local(chat.pictures[id], token: token) { faces[id] = path }
        }
        return faces
    }

    /// How many older messages one scroll back asks for: the helper's batch (`paginateBatch` in apps/chatd).
    static let olderStep = ChatHistory.step

    /// Scrolling back in the chat Nook shows as `name` in `app`: the helper first brings in the next
    /// batch of older messages from the app (WhatsApp asks the phone), then Nook reads the batch before `before` from
    /// it. No cap: each scroll back goes on from the oldest message Nook shows. The batch as a chat, and whether there
    /// is still more before it.
    func older(app: String, name: String, before: Date) async throws -> (chat: BridgedChat?, hasMore: Bool) {
        guard let token = Self.token, let id = chatID(app: app, name: name), let chat = chats[id] else { return (nil, false) }
        let answer = try await call("POST", Self.path(id) + "/paginate", [:], token: token, timeout: 75,
                                    failure: tr("chat.action.failed"))
        let more = (ChatJSON.object(answer)?["hasMore"] as? Bool) ?? false
        let millis = Int64((before.timeIntervalSince1970 * 1000).rounded(.down))
        let read = try await get(Self.path(id) + "/messages", ["limit": String(Self.olderStep), "before": String(millis)], token: token)
        let messages = await withFiles(ChatServiceData.messages(read, chat: chat).filter { $0.date < before }, token: token)
        var bridged = BridgedChat(app: app, name: name, messages: messages, unread: nil,
                                  members: chat.members.isEmpty ? nil : chat.members,
                                  account: chat.account ?? ChatLinker.shared.accountName(for: app))
        let faces = await faces(of: messages, in: chat, token: token)
        if !faces.isEmpty { bridged.faces = faces }
        // The helper may still hold older ones it brought in earlier, even when the app has nothing more to send.
        let stored = (read["items"] as? [Any])?.count ?? 0
        return (messages.isEmpty ? nil : bridged, more || stored >= Self.olderStep)
    }

    /// The messages with their files on this Mac (see `local`).
    private func withFiles(_ messages: [InboxMessage], token: String) async -> [InboxMessage] {
        await ChatMedia.fetchingFiles(messages) { [weak self] message in
            await self?.local(message.media?.source, token: token)
        }
    }

    /// Where a file the helper names is on this Mac: a `file://` one as it is, an `mxc://` one once the helper downloaded
    /// it through its own API (it says where it put it). Nothing is fetched from anywhere but the helper on this Mac.
    /// The helper moves a file into its media folder before it knows its address, so what it names is whole.
    private func local(_ source: String?, token: String) async -> String? {
        guard let source else { return nil }
        if let url = URL(string: source), url.isFileURL {
            ChatMedia.markWhole(url.path)
            return url.path
        }
        guard source.hasPrefix("mxc://") || source.hasPrefix("localmxc://") else { return nil }
        if let known = downloaded[source], FileManager.default.fileExists(atPath: known) { return known }
        var request = URLRequest(url: Self.base.appendingPathComponent("v1/assets/download"))
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["url": source])
        guard let answer = try? await ConnectorHTTP.session.data(for: request),
              (answer.1 as? HTTPURLResponse)?.statusCode == 200,
              let local = (ChatJSON.object(answer.0)?["srcURL"] as? String).flatMap({ URL(string: $0) }), local.isFileURL else { return nil }
        downloaded[source] = local.path
        ChatMedia.markWhole(local.path)
        return local.path
    }

    /// A chat you opened in Nook: read again at the next turn, so it shows what the app has now, also what the live line
    /// did not tell. False when the helper does not hold this chat.
    @discardableResult
    func refresh(app: String, name: String) -> Bool {
        guard let id = chatID(app: app, name: name) else { return false }
        stale.insert(id)
        return true
    }

    // MARK: Sending

    /// The helper's id of the chat Nook shows as `name` in `app`, once the helper brought it in.
    func chatID(app: String, name: String) -> String? {
        isReady ? chatIDs[app + "|" + name] : nil
    }

    /// The people you can tag in a group the helper links: everyone it lists in it but you, by their id in the helper.
    func tagPeople(_ chat: String) -> [ChatTagPerson] {
        guard let found = chats[chat], found.isGroup else { return [] }
        return found.people.filter { $0.key != found.me }.map { ChatTagPerson(name: $0.value, id: $0.key) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// What every app the helper links can take from Nook: text and files; a poll, a place or a contact goes as text.
    var sends: Set<ChatOutgoing.Kind> { ChatOutgoing.Kind.everything }

    /// Sends what you typed, or a file, a place or a contact card, to a chat the helper brought in (Instagram, Signal,
    /// Messenger…), as an answer to `replyTo` (a message's id in Nook) when set. The helper hands it to the app; the
    /// chat shows it at the next read. Throws with a sentence you can act on.
    func send(text: String? = nil, _ outgoing: ChatOutgoing? = nil, to chat: String, replyTo: String? = nil) async throws {
        guard let token = Self.token else { throw NookError(tr("chats.service.unreachable")) }
        let messages = Self.path(chat) + "/messages"
        let answered = replyTo.flatMap { ChatServiceData.networkID($0, chat: chat) }
        var request: WASendRequest
        if let outgoing {
            // The helper's networks take no poll from Nook: it goes as text, with numbered options.
            if case .poll = outgoing { return try await send(text: outgoing.text, to: chat, replyTo: replyTo) }
            var uploadID: String?
            if case .file(let file) = outgoing {
                guard !file.tooLarge, let data = try? Data(contentsOf: file.url, options: .mappedIfSafe) else {
                    throw NookError(tr("chat.compose.tooLarge", file.name))
                }
                let upload = WASend.serviceUpload(file, data: data)
                guard let id = WASend.serviceUploadID(try await post(upload.path, upload.json ?? [:], token: token, timeout: 120)) else {
                    throw NookError(tr("chat.compose.notSent"))
                }
                uploadID = id
            }
            request = WASend.serviceMessage(outgoing, path: messages, uploadID: uploadID, replyTo: answered)
        } else {
            let body = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { throw NookError(tr("whatsapp.reply.empty")) }
            request = WASendRequest(path: messages, json: ["text": body])
            if let answered { request.json?["replyToMessageID"] = answered }
            // "@Name" of someone in the chat: the helper makes it the app's own tag.
            let tagged = ChatTags.found(in: body, people: tagPeople(chat)).map { ["id": $0.person.id, "name": $0.person.name] }
            if !tagged.isEmpty { request.json?["mentions"] = tagged }
        }
        _ = try await post(request.path, request.json ?? [:], token: token, timeout: 30)
        // The chat is read again at the next turn, with the message just sent.
        stale.insert(chat)
    }

    // MARK: Doing things in a chat

    /// Marks the chat read in its app, up to its newest message: the other side sees it was read.
    func markRead(_ chat: String) async throws {
        try await act("POST", Self.path(chat) + "/read", [:], chat: chat)
    }

    /// Marks the chat unread in its app, so it waits there too.
    func markUnread(_ chat: String) async throws {
        try await act("POST", Self.path(chat) + "/unread", [:], chat: chat)
    }

    /// Your emoji on a message (Nook's id of it); `mine` takes yours back instead.
    func react(_ emoji: String, to message: String, in chat: String, mine: Bool) async throws {
        guard let id = ChatServiceData.networkID(message, chat: chat) else { throw NookError(tr("chat.action.failed")) }
        let reactions = Self.path(chat) + "/messages/" + ChatJSON.segment(id) + "/reactions"
        if mine {
            try await act("DELETE", reactions + "/" + ChatJSON.segment(emoji), nil, chat: chat)
        } else {
            try await act("POST", reactions, ["reactionKey": emoji], chat: chat)
        }
    }

    /// Your vote on a poll (its options' texts; an empty choice takes it back), where the chat's network takes votes.
    func vote(_ choice: [String], on message: String, in chat: String) async throws {
        guard let id = ChatServiceData.networkID(message, chat: chat) else { throw NookError(tr("chat.poll.failed")) }
        try await act("POST", Self.path(chat) + "/messages/" + ChatJSON.segment(id) + "/vote", ["answers": choice], chat: chat)
    }

    /// Changes the text of your message.
    func edit(_ message: String, in chat: String, to text: String) async throws {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw NookError(tr("whatsapp.reply.empty")) }
        guard let id = ChatServiceData.networkID(message, chat: chat) else { throw NookError(tr("chat.action.failed")) }
        try await act("PUT", Self.path(chat) + "/messages/" + ChatJSON.segment(id), ["text": body], chat: chat)
    }

    /// Deletes your message for everyone in the chat, where its app can.
    func delete(_ message: String, in chat: String) async throws {
        guard let id = ChatServiceData.networkID(message, chat: chat) else { throw NookError(tr("chat.action.failed")) }
        try await act("DELETE", Self.path(chat) + "/messages/" + ChatJSON.segment(id), nil, query: [URLQueryItem(name: "forEveryone", value: "true")],
                      chat: chat)
    }

    /// Pins or unpins the chat in its app.
    func setPinned(_ pinned: Bool, chat: String) async throws {
        try await act("PATCH", Self.path(chat), ["isPinned": pinned], chat: chat)
        chats[chat]?.isPinned = pinned
    }

    /// Mutes or unmutes the chat's notifications in its app.
    func setMuted(_ muted: Bool, chat: String) async throws {
        try await act("PATCH", Self.path(chat), ["isMuted": muted], chat: chat)
        chats[chat]?.isMuted = muted
    }

    /// Archives the chat in its app: it leaves the list there, and here.
    func archive(_ chat: String) async throws {
        try await act("POST", Self.path(chat) + "/archive", ["archived": true], chat: chat)
        chats[chat] = nil
    }

    /// One change in a chat; the chat is read again right after, to show it.
    private func act(_ method: String, _ path: String, _ json: [String: any Sendable]?, query: [URLQueryItem] = [],
                     chat: String) async throws {
        // Said as a chat's own failure: where Nook reads the chat from is not something to show here.
        guard let token = Self.token else { throw NookError(tr("chat.action.failed")) }
        _ = try await call(method, path, json, query: query, token: token, timeout: 30, failure: tr("chat.action.failed"), plain: true)
        stale.insert(chat)
        onChange()
    }

    private func post(_ path: String, _ json: [String: any Sendable], token: String, timeout: TimeInterval) async throws -> Data {
        try await call("POST", path, json, token: token, timeout: timeout, failure: tr("chat.compose.notSent"))
    }

    /// One request to the local service; `plain` keeps its errors to `failure` (no service name in them).
    func call(_ method: String, _ path: String, _ json: [String: any Sendable]?, query: [URLQueryItem] = [],
                      token: String, timeout: TimeInterval, failure: String, plain: Bool = false) async throws -> Data {
        var components = URLComponents(url: Self.base, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw NookError(failure) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ConnectorHTTP.session(timeout: timeout).data(for: request)
        } catch {
            throw NookError(plain ? failure : tr("chats.service.unreachable"))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw NookError(plain ? failure : tr("chats.service.unreachable")) }
        guard (200..<300).contains(code) else {
            // The chat app's own reason, when it gives one (too old to edit, not allowed…).
            throw NookError(failure + " " + (ChatServiceData.errorMessage(data) ?? "HTTP \(code)"))
        }
        return data
    }

    func get(_ path: String, _ parameters: [String: String], token: String) async throws -> [String: Any] {
        var components = URLComponents(url: Self.base, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = path
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw NookError(path) }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ConnectorHTTP.session.data(for: request)
        } catch {
            throw NookError(tr("chats.service.unreachable"))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw NookError(tr("chats.service.unreachable")) }
        guard (200..<300).contains(code), let json = ChatJSON.object(data) else { throw NookError("HTTP \(code)") }
        return json
    }
}

// MARK: Slack

/// Your Slack direct messages and group messages, with their history, through Slack's Web API: with the sign-in of
/// Slack's website after you signed in on slack.com (`SlackWebSession`), or with a user token you set in Settings ›
/// Chats (kept in the Keychain; reading needs im:history, mpim:history, im:read, mpim:read, users:read and files:read).
/// Only Slack is asked, and only for your own conversations. After your own click it also writes there, as Slack's own
/// app does: text and files, answers in a thread, emoji, your messages' edits and deletions, and marking a
/// conversation read. A pasted token needs chat:write, reactions:write, files:write, im:write and mpim:write for that;
/// without one, Slack's refusal names the scope it misses.
@MainActor
final class SlackBridge: ChatHistoryBridge, ChatSearchBridge {
    let app = "slack"
    /// `conversations.history` leaves a deleted message out (one with answers stays as a tombstone, read as deleted).
    var historyOmitsDeleted: Bool { true }
    /// While Slack's real-time line is open a read only catches what it may have missed; without it, once a minute.
    var interval: TimeInterval { live.isLive ? 120 : 60 }
    private(set) var isWorking = false
    /// Slack's real-time line said a conversation changed: its turn comes at once.
    var onChange: () -> Void = {}
    /// The real-time line is open: messages, edits, deletions, emoji, typing and reads come in the moment they happen.
    var isLive: Bool { live.isLive }
    private let live = SlackLiveStream()
    /// When to ask `rtm.connect` again after Slack handed out no line (a pasted token of a newer Slack app), or the
    /// line could not be opened: not at every read.
    private var liveRetry: Date?
    private static let liveRetryGap: TimeInterval = 600
    /// The next read comes because the line said something changed: it asks only the conversations that did, not the
    /// dozen of a usual turn, so a busy workspace stays well within Slack's rate limits.
    private var liveTurn = false
    /// When `client.counts` was last asked, and whether the line said a conversation was read since: a live read asks it
    /// only then (or once a minute), not for every message.
    private var countsAt: Date?
    private var countsDue = false
    private static let countsGap: TimeInterval = 60

    /// Where the token is kept.
    static let tokenAccount = "chats.slack.token"

    /// What Slack is asked with: the website's sign-in, else the token you pasted. Nil once Slack is linked through
    /// Nook's chat helper, so it is not read twice.
    static var auth: SlackData.Auth? {
        guard !ChatHelper.linked("slack") else { return nil }
        if let web = SlackWebSession.shared.auth { return web }
        guard let token = CloudHelp.secret(tokenAccount), token.hasPrefix("xox") else { return nil }
        return SlackData.Auth(token: token)
    }

    /// The token you pasted, if that is how Slack is linked.
    static var token: String? {
        guard let auth = Self.auth, auth.cookie == nil else { return nil }
        return auth.token
    }

    /// Conversations read in one go: the most recently active first, then a few of the others in turn, so every one is
    /// read sooner or later without passing Slack's rate limits.
    private static let perRead = 12
    private static let rotating = 4
    private static let firstHistory = 30
    /// Pages of newer messages one later read follows at most per conversation (30 each).
    private static let catchUpPages = 5

    private var me: String?
    private var users: [String: String] = [:]
    /// Each person's profile picture address, and where it is on this Mac once fetched.
    private var avatars: [String: String] = [:]
    /// What Slack says of each person (status, title, email…), by their id, from the same people list.
    private var profiles: [String: ChatProfile] = [:]
    private var avatarFiles: [String: String] = [:]
    /// The picture each direct message was last handed with, so a changed photo reaches the list without a new message.
    private var handedAvatars: [String: String] = [:]
    private var usersAt: Date?
    private var conversations: [SlackData.Conversation] = [] {
        didSet { conversationByID = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    /// The same by id, for what the live line says (a word of someone typing comes every few seconds).
    private var conversationByID: [String: SlackData.Conversation] = [:]
    private var conversationsAt: Date?
    /// The newest message read per conversation (Slack's `ts`), to ask only for what is newer.
    private var newest: [String: String] = [:]
    /// The latest activity seen per conversation, to read the busiest first.
    private var active: [String: Double] = [:]
    /// The people of each group conversation, by name, asked once.
    private var people: [String: [String]] = [:]
    /// A group's other people by their Slack user id, per conversation, to tag them.
    private var memberIDs: [String: [String]] = [:]
    private var turn = 0
    /// Conversations changed from Nook, to read at once, with the messages (their `ts`) to read again: one you edited or
    /// put an emoji on, which a read of only the newer messages would not bring back.
    private var stale: [String: Set<String>] = [:]
    /// Messages deleted for everyone, per conversation (their id in Nook): yours deleted from Nook, and anyone's the
    /// real-time line said was deleted. The next read passes them on, so the chat keeps them as deleted.
    private var gone: [String: [String]] = [:]
    /// Where you stand in each conversation as Slack says (`client.counts`), and the newest messages read of each (their
    /// `ts`, whether yours), to count what is unread in Slack itself.
    private var lastRead: [String: String] = [:]
    private var recent: [String: [(ts: Double, mine: Bool)]] = [:]
    private static let counted = 100

    var isReady: Bool { Self.auth != nil }

    init() {
        live.onEvent = { [weak self] event in self?.heard(event) }
        // What changed while the line was down is not told: every conversation is read again, the busiest first.
        live.onDrop = { [weak self] in
            guard let self else { return }
            for conversation in self.conversations where self.newest[conversation.id] != nil {
                self.stale[conversation.id, default: []].formUnion([])
            }
            self.onChange()
        }
    }

    /// Closes the real-time line (Nook stops reading chats, or Slack was signed out).
    func stop() {
        live.disconnect()
        liveRetry = nil
    }

    /// Forgets what was read (a new token may be another workspace).
    func reset() {
        stop()
        me = nil
        users = [:]
        avatars = [:]
        avatarFiles = [:]
        handedAvatars = [:]
        usersAt = nil
        conversations = []
        conversationsAt = nil
        newest = [:]
        active = [:]
        people = [:]
        memberIDs = [:]
        stale = [:]
        gone = [:]
        lastRead = [:]
        countsAt = nil
        countsDue = false
        recent = [:]
        isWorking = false
    }

    func read() async throws -> [BridgedChat] {
        guard let auth = Self.auth else {
            isWorking = false
            stop()
            return []
        }
        do {
            if me == nil { me = SlackData.me(try await call("auth.test", [:], auth: auth)) }
            await openLive(auth: auth)
            if usersAt.map({ Date().timeIntervalSince($0) > 3600 }) ?? true {
                let members = try await pages("users.list", ["limit": "200"], auth: auth, maxPages: 5)
                users = members.reduce(into: [:]) { $0.merge(SlackData.users($1)) { a, _ in a } }
                avatars = members.reduce(into: [:]) { $0.merge(SlackData.avatars($1)) { a, _ in a } }
                profiles = members.reduce(into: [:]) { $0.merge(SlackData.people($1)) { a, _ in a } }
                usersAt = Date()
            }
            if conversationsAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                conversations = try await pages("conversations.list", ["types": "im,mpim", "exclude_archived": "true", "limit": "200"],
                                                auth: auth, maxPages: 5).flatMap(SlackData.conversations)
                for conversation in conversations { active[conversation.id] = max(active[conversation.id] ?? 0, conversation.updated) }
                conversationsAt = Date()
            }
            uniqueNames = ChatNames.unique(conversations.map {
                ChatNames.Chat(id: $0.id, app: app, name: SlackData.chatName($0, users: users, me: me))
            })
            // Where you stand in each conversation, as Slack's website asks it (Slack answers it for the website's sign-in):
            // reading a chat in Slack reads it in Nook too. A pasted token gets no answer to that: it asks each
            // conversation that may still be unread instead. Without either Nook counts new messages itself.
            // A live read of a new message keeps where you stood: only a read elsewhere (or a minute) asks again.
            let quick = liveTurn && live.isLive && !countsDue && !lastRead.isEmpty
                && countsAt.map { Date().timeIntervalSince($0) < Self.countsGap } ?? false
            let counts = quick ? nil : try? await call("client.counts", [:], auth: auth)
            if !quick {
                countsAt = Date()
                countsDue = false
            }
            var marks = quick ? lastRead : counts.map(SlackData.readMarks) ?? [:]
            if marks.isEmpty { marks = await infoMarks(auth: auth) }
            // The same answer says each conversation's newest message: one newer than Nook read is read now, before the
            // busiest, so a message in a quiet conversation never waits for its turn in the rotation.
            let latest = counts.map(SlackData.latest) ?? [:]
            for (id, last) in latest {
                active[id] = max(active[id] ?? 0, last)
                if let read = newest[id].flatMap(Double.init), last > read + 0.000_000_5 {
                    stale[id, default: []].formUnion([])
                }
            }
            var handed = Set<String>()
            var chats: [BridgedChat] = []
            // The conversations read before one that fails already moved `newest` on: their messages must still go to the
            // inbox, or they never come again. The failed one is read again next time; a rate limit or a lost sign-in
            // ends this round.
            var failure: Error?
            // Every picked conversation is asked side by side (`ChatParallel`): as many requests as before, in a fraction
            // of the time. What Nook remembers of each is written below, one after another, in their order.
            let picked = pick(onlyChanged: liveTurn && live.isLive)
            liveTurn = false
            // A conversation Slack says has nothing newer is read as its newest messages instead of only what is newer
            // (which would be nothing): as many requests, and an edit, an emoji or a deletion by someone else of a recent
            // message shows, also without the live line.
            // Not while the live line is open: it tells every edit, emoji and deletion itself.
            let rereads: Set<String> = live.isLive ? [] : Set(picked.filter { conversation in
                guard stale[conversation.id] == nil, let read = newest[conversation.id].flatMap(Double.init),
                      let last = latest[conversation.id] else { return false }
                return last <= read + 0.000_000_5
            }.map(\.id))
            // The messages of those read before (their time in microseconds): their files are not asked for again, since
            // the inbox keeps the file it has (`ChatInbox.media`).
            let known: [String: Set<Int64>] = Dictionary(uniqueKeysWithValues: rereads.map { id in
                (id, Set((recent[id] ?? []).map { SlackData.micros($0.ts) }))
            })
            let asked = await ChatParallel.ask(picked) { [self] conversation -> ChatParallel.Asked<SlackRead> in
                await ChatParallel.asking {
                    var parameters = ["channel": conversation.id, "limit": String(Self.firstHistory)]
                    if let ts = newest[conversation.id], !rereads.contains(conversation.id) { parameters["oldest"] = ts }
                    // After the first read every page newer than the last one read comes in, not only the newest 30: a
                    // busy conversation would otherwise skip what came between two reads for good.
                    let jsons = try await pages("conversations.history", parameters, auth: auth,
                                                maxPages: newest[conversation.id] == nil ? 1 : Self.catchUpPages)
                    var read = jsons.flatMap { SlackData.messages($0, conversation: conversation, users: users, me: me) }
                    if let staleList = stale[conversation.id], !staleList.isEmpty {
                        var readIDs = Set(read.map(\.id))
                        for ts in staleList {
                            let again = try await call("conversations.history", [
                                "channel": conversation.id, "oldest": ts, "latest": ts, "inclusive": "true", "limit": "1",
                            ], auth: auth)
                            for message in SlackData.messages(again, conversation: conversation, users: users, me: me)
                            where readIDs.insert(message.id).inserted {
                                read.append(message)
                            }
                        }
                    }
                    let seen = known[conversation.id] ?? []
                    let fresh = read.filter { !seen.contains(SlackData.micros($0.date.timeIntervalSince1970)) }
                    let again = read.filter { seen.contains(SlackData.micros($0.date.timeIntervalSince1970)) }
                    return SlackRead(listed: jsons.flatMap { $0["messages"] as? [[String: Any]] ?? [] },
                                     messages: (await withFiles(fresh, auth: auth) + again).sorted { $0.date < $1.date })
                }
            }
            for (conversation, reply) in zip(picked, asked) {
                let listed: [[String: Any]]
                let messages: [InboxMessage]
                switch reply {
                case .answered(let read)?:
                    listed = read.listed
                    messages = read.messages
                case .failed(let error)?, .refused(let error)?:
                    failure = error
                    continue
                case nil:
                    continue
                }
                stale[conversation.id] = nil
                if let last = listed.compactMap({ $0["ts"] as? String })
                    .max(by: { (Double($0) ?? 0) < (Double($1) ?? 0) }) {
                    newest[conversation.id] = last
                    active[conversation.id] = max(active[conversation.id] ?? 0, Double(last) ?? 0)
                } else if newest[conversation.id] == nil {
                    newest[conversation.id] = "0"
                }
                var deleted = gone.removeValue(forKey: conversation.id) ?? []
                // Read again whole: a message of someone else read before that the page should hold but lacks was
                // deleted (Slack leaves a deleted message out of its history).
                if rereads.contains(conversation.id) {
                    let missing = SlackData.missing(recent[conversation.id] ?? [], listed: listed)
                        .map { SlackData.messageID(conversation: conversation.id, ts: $0) }
                    deleted += missing.filter { !deleted.contains($0) }
                }
                guard !messages.isEmpty || !deleted.isEmpty else { continue }
                let picture = await avatar(of: conversation.user)
                if conversation.isGroup, people[conversation.id] == nil {
                    // One refused list (a missing scope) leaves the group without its people, not without its messages.
                    let json = try? await call("conversations.members", ["channel": conversation.id, "limit": "200"], auth: auth)
                    people[conversation.id] = json.map { SlackData.members($0, users: users, me: me) } ?? []
                    memberIDs[conversation.id] = (json?["members"] as? [String] ?? []).filter { $0 != me }
                }
                let members = people[conversation.id] ?? []
                remember(messages, in: conversation.id)
                handed.insert(conversation.id)
                if let picture { handedAvatars[conversation.id] = picture }
                var bridged = BridgedChat(app: app, name: shownName(conversation),
                                          messages: messages, unread: unread(conversation.id, marks: marks), avatar: picture,
                                          members: members.isEmpty ? nil : members, deleted: deleted)
                bridged.profile = profile(of: conversation)
                if conversation.isGroup {
                    // Each sender's profile photo, for the face beside their messages.
                    var faces: [String: String] = [:]
                    for user in Set(messages.compactMap(\.senderID)) {
                        if let face = await avatar(of: user) { faces[user] = face }
                    }
                    if !faces.isEmpty { bridged.faces = faces }
                }
                chats.append(bridged)
            }
            // A chat read (or marked unread) in Slack since, without a new message: its count follows.
            for conversation in conversations where !handed.contains(conversation.id) && recent[conversation.id] != nil
                && marks[conversation.id] != nil && marks[conversation.id] != lastRead[conversation.id] {
                chats.append(BridgedChat(app: app, name: shownName(conversation), messages: [],
                                         unread: unread(conversation.id, marks: marks)))
                handed.insert(conversation.id)
            }
            // Someone changed their photo (the people list names another address for it): the chat shows the new one.
            for conversation in conversations where !handed.contains(conversation.id) {
                guard let user = conversation.user, let before = handedAvatars[conversation.id],
                      let address = avatars[user], let url = URL(string: address),
                      ChatMedia.avatarDestination(key: "slack-avatar-" + user, source: address,
                                                  ext: url.pathExtension.isEmpty ? "png" : url.pathExtension).path != before,
                      let picture = await avatar(of: user), picture != before else { continue }
                handedAvatars[conversation.id] = picture
                chats.append(BridgedChat(app: app, name: shownName(conversation), messages: [],
                                         unread: nil, avatar: picture))
            }
            if !marks.isEmpty { lastRead = marks }
            if chats.isEmpty, let failure { throw failure }
            isWorking = true
            return chats
        } catch {
            isWorking = false
            throw error
        }
    }

    /// What Slack answered for one conversation: the raw messages (for the newest `ts`), and the messages as Nook shows
    /// them with their files.
    private struct SlackRead {
        var listed: [[String: Any]]
        var messages: [InboxMessage]
    }

    /// What Slack says of a conversation: the person's status, title, email and the rest in a direct message; a group's
    /// topic, maker and date.
    private func profile(of conversation: SlackData.Conversation) -> ChatProfile? {
        if let user = conversation.user, !conversation.isGroup { return profiles[user] }
        let profile = ChatProfile(about: conversation.about, created: conversation.created,
                                  createdBy: conversation.creator.map { $0 == me ? ChatMembership.me : users[$0] ?? $0 })
        return profile.isEmpty ? nil : profile
    }

    /// How many conversations a read asks `conversations.info` at most, the busiest first.
    private static let infoChecks = 10

    /// Where you stand in each conversation for a pasted token, which `client.counts` does not answer: what was known,
    /// with the conversations that may still be unread asked again through `conversations.info` (it tells any user token
    /// its `last_read`). One whose newest message is yours, or that Slack already counted as read, is not asked until
    /// someone writes again. A conversation that refuses is left to Nook's own count.
    private func infoMarks(auth: SlackData.Auth) async -> [String: String] {
        let open = conversations.filter { conversation in
            guard let known = recent[conversation.id], known.last?.mine == false else { return false }
            return lastRead[conversation.id].map { SlackData.unread(known, lastRead: $0) > 0 } ?? true
        }
        var marks = lastRead
        for conversation in open.sorted(by: { (active[$0.id] ?? 0) > (active[$1.id] ?? 0) }).prefix(Self.infoChecks) {
            guard let json = try? await call("conversations.info", ["channel": conversation.id], auth: auth),
                  let read = SlackData.readMark(info: json) else { continue }
            marks[conversation.id] = read
        }
        return marks
    }

    /// The newest messages read of a conversation, to count from.
    private func remember(_ messages: [InboxMessage], in conversation: String) {
        var known = recent[conversation] ?? []
        var seen = Set(known.map(\.ts))
        for message in messages {
            let ts = message.date.timeIntervalSince1970
            if seen.insert(ts).inserted { known.append((ts, message.isMine)) }
        }
        recent[conversation] = Array(known.sorted { $0.ts < $1.ts }.suffix(Self.counted))
    }

    /// The conversation's unread count in Slack itself, when Slack said where you stand; nil lets Nook count.
    private func unread(_ conversation: String, marks: [String: String]) -> Int? {
        guard let read = marks[conversation] else { return nil }
        return SlackData.unread(recent[conversation] ?? [], lastRead: read)
    }

    /// The conversation Nook shows as `name`.
    /// The people you can tag in the conversation Nook shows as `name`: a group's other people by name, each by their
    /// Slack user id.
    func tagPeople(_ name: String) -> [ChatTagPerson] {
        guard let conversation = conversation(name) else { return [] }
        return (memberIDs[conversation.id] ?? []).compactMap { id in users[id].map { ChatTagPerson(name: $0, id: id) } }
    }

    /// The name a conversation shows in Nook: two different ones of one name are told apart (`ChatNames`), made once
    /// per read: every lookup by name goes through all of them.
    private var uniqueNames: [String: String] = [:]

    private func shownName(_ conversation: SlackData.Conversation) -> String {
        uniqueNames[conversation.id] ?? SlackData.chatName(conversation, users: users, me: me)
    }

    private func conversation(_ name: String) -> SlackData.Conversation? {
        let key = ChatInbox.key(app: app, chat: name)
        return conversations.first { ChatInbox.key(app: app, chat: shownName($0)) == key }
    }

    func canLoadOlder(name: String) -> Bool { isReady && conversation(name) != nil }

    /// Scrolling back: Slack's history before `before`, a page at a time, as far back as the workspace keeps it.
    func older(name: String, before: Date, oldestID: String?) async throws -> (chat: BridgedChat?, hasMore: Bool) {
        guard let auth = Self.auth, let conversation = conversation(name) else { return (nil, false) }
        let json = try await call("conversations.history", [
            "channel": conversation.id, "limit": String(ChatHistory.step), "inclusive": "false",
            "latest": String(format: "%.6f", before.timeIntervalSince1970),
        ], auth: auth)
        let read = SlackData.messages(json, conversation: conversation, users: users, me: me).filter { $0.date < before }
        let messages = await withFiles(read, auth: auth)
        let more = (json["has_more"] as? Bool) ?? false
        // A page of nothing to show (people joining, bot notes) is not the start: the next one goes on from its oldest.
        if messages.isEmpty, more, let oldest = (json["messages"] as? [[String: Any]])?.compactMap({ ($0["ts"] as? String).flatMap(Double.init) }).min(),
           oldest < before.timeIntervalSince1970 {
            return try await older(name: name, before: Date(timeIntervalSince1970: oldest), oldestID: nil)
        }
        let members = people[conversation.id] ?? []
        let chat = messages.isEmpty ? nil : BridgedChat(app: app, name: name, messages: messages, unread: nil,
                                                        members: members.isEmpty ? nil : members)
        return (chat, more)
    }

    // MARK: Search everything

    /// Slack's own search (`search.messages`), as far back as the workspace keeps: with the website's sign-in, or a
    /// pasted token with search:read. Only the conversations Nook reads are kept, so a hit opens a chat it shows.
    var searchesHistory: Bool { isReady && !conversations.isEmpty }

    func searchHistory(_ words: [String], limit: Int) async throws -> [BridgedChat] {
        guard let auth = Self.auth, !words.isEmpty else { return [] }
        let known = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [(chat: BridgedChat, messages: [InboxMessage])] = []
        for word in words {
            let json = try await call("search.messages", [
                "query": word, "count": String(min(limit, 100)), "sort": "timestamp", "sort_dir": "desc",
            ], auth: auth)
            let matches = ((json["messages"] as? [String: Any])?["matches"] as? [[String: Any]]) ?? []
            for match in matches {
                guard let id = (match["channel"] as? [String: Any])?["id"] as? String, let conversation = known[id] else { continue }
                let messages = SlackData.messages(["messages": [match]], conversation: conversation, users: users, me: me)
                    .filter { ChatHistorySearch.matches($0, [word]) }
                guard !messages.isEmpty else { continue }
                let name = shownName(conversation)
                found.append((BridgedChat(app: app, name: name, messages: [], unread: nil), messages))
            }
        }
        return ChatHistorySearch.chats(found)
    }

    /// A person's profile photo (a direct message's picture, a group sender's face), fetched once per picture (a public address, no
    /// token sent). A changed photo has another address in the people list (read again every hour), so it is saved as
    /// another file and the list shows the new one; one that cannot be fetched keeps the photo before.
    private func avatar(of user: String?) async -> String? {
        guard let user else { return nil }
        let key = "slack-avatar-" + user
        guard let address = avatars[user], let url = URL(string: address), url.scheme == "https" else {
            return avatarFiles[user].flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        }
        let target = ChatMedia.avatarDestination(key: key, source: address, ext: url.pathExtension.isEmpty ? "png" : url.pathExtension)
        if FileManager.default.fileExists(atPath: target.path) {
            avatarFiles[user] = target.path
            return target.path
        }
        guard let answer = try? await ConnectorHTTP.session.data(from: url),
              (answer.1 as? HTTPURLResponse)?.statusCode == 200, answer.0.count < 2_000_000 else {
            return avatarFiles[user].flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? answer.0.write(to: target, options: .atomic)) != nil else { return nil }
        ChatMedia.dropOtherAvatars(key: key, keeping: target)
        avatarFiles[user] = target.path
        return target.path
    }

    /// The messages with their files fetched from Slack (with the token, only from Slack's own addresses), so a photo,
    /// GIF or voice clip shows as itself. One that cannot be fetched (the token lacks files:read) stays a file to open
    /// in Slack.
    private func withFiles(_ messages: [InboxMessage], auth: SlackData.Auth) async -> [InboxMessage] {
        await ChatMedia.fetchingFiles(messages) { message in
            guard let media = message.media, let source = media.source,
                  let url = URL(string: source), SlackData.isSlack(url) else { return nil }
            let target = ChatMedia.destination(key: message.id, name: media.name ?? url.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) {
                ChatMedia.markWhole(target.path)
                return target.path
            }
            let request = Self.request(url, auth: auth)
            guard let answer = try? await ConnectorHTTP.session.data(for: request),
                  let response = answer.1 as? HTTPURLResponse, response.statusCode == 200,
                  answer.0.count <= ChatMedia.maxBytes,
                  // Without the right scope Slack answers with its sign-in page instead of the file.
                  !(response.mimeType ?? "").contains("html") else { return nil }
            let saved = await Task.detached(priority: .userInitiated) { ChatMedia.save(answer.0, to: target) }.value
            return saved ? target.path : nil
        }
    }

    /// The conversations to read now: the ones changed from Nook, never read ones and the busiest, then a few others
    /// in turn.
    /// With `onlyChanged` (a read the real-time line asked for) only the changed and never read ones.
    private func pick(onlyChanged: Bool = false) -> [SlackData.Conversation] {
        let ordered = conversations.sorted { (active[$0.id] ?? 0) > (active[$1.id] ?? 0) }
        let changed = ordered.filter { stale[$0.id] != nil || gone[$0.id] != nil }
        let others = ordered.filter { stale[$0.id] == nil && gone[$0.id] == nil }
        let unread = others.filter { newest[$0.id] == nil }
        let busy = others.filter { newest[$0.id] != nil }
        var picked = Array((changed + unread).prefix(Self.perRead))
        guard !onlyChanged else { return picked }
        let room = Self.perRead - picked.count
        guard room > 0 else { return picked }
        picked += busy.prefix(max(0, room - Self.rotating))
        let rest = Array(busy.dropFirst(max(0, room - Self.rotating)))
        if !rest.isEmpty {
            for offset in 0..<min(Self.rotating, rest.count, room) { picked.append(rest[(turn + offset) % rest.count]) }
            turn += Self.rotating
        }
        return picked
    }

    private func pages(_ method: String, _ parameters: [String: String], auth: SlackData.Auth, maxPages: Int) async throws -> [[String: Any]] {
        var results: [[String: Any]] = []
        var cursor: String?
        for _ in 0..<maxPages {
            var query = parameters
            if let cursor { query["cursor"] = cursor }
            let json = try await call(method, query, auth: auth)
            results.append(json)
            cursor = SlackData.nextCursor(json)
            if cursor == nil { break }
        }
        return results
    }

    /// A request to Slack with the token, and the website's cookie when it is signed in that way (sent as given, not
    /// mixed with cookies of the session).
    private static func request(_ url: URL, auth: SlackData.Auth) -> URLRequest {
        var request = URLRequest(url: url)
        for (name, value) in auth.headers { request.setValue(value, forHTTPHeaderField: name) }
        if auth.cookie != nil { request.httpShouldHandleCookies = false }
        return request
    }

    private func call(_ method: String, _ parameters: [String: String], auth: SlackData.Auth) async throws -> [String: Any] {
        var components = URLComponents(string: "https://slack.com/api/" + method)!
        components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw NookError("Slack: \(method)") }
        return try await answer(Self.request(url, auth: auth))
    }

    /// A change through Slack's Web API (chat.postMessage, reactions.add…), its fields sent as a form, as Slack's own
    /// clients do. A refusal in `ignoring` ("already_reacted") means it is so already, and counts as done.
    private func post(_ method: String, _ fields: [String: String], auth: SlackData.Auth,
                      ignoring: Set<String> = []) async throws -> [String: Any] {
        guard let url = URL(string: "https://slack.com/api/" + method) else { throw NookError("Slack: \(method)") }
        var request = Self.request(url, auth: auth)
        request.httpMethod = "POST"
        request.httpBody = SlackData.form(fields)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return try await answer(request, ignoring: ignoring)
    }

    /// Slack's answer to a request: its JSON, or an error that says why not (too many requests, or Slack's own reason,
    /// such as the scope a pasted token misses).
    private func answer(_ request: URLRequest, ignoring: Set<String> = []) async throws -> [String: Any] {
        var request = request
        request.setValue("Nook", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await ConnectorHTTP.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 { throw NookError(tr("chats.slack.rateLimited"), kind: .rateLimited) }
        if code == 401 { throw NookError(tr("chats.slack.signInAgain"), kind: .auth) }
        guard (200..<300).contains(code), let json = ChatJSON.object(data) else { throw NookError("Slack: HTTP \(code)") }
        // A lost sign-in says so as one, as Teams and Snapchat do: the read stops at once and Settings asks to sign in.
        if SlackData.signedOut(json) { throw NookError(tr("chats.slack.signInAgain"), kind: .auth) }
        if let error = SlackData.error(json), !ignoring.contains((json["error"] as? String) ?? "") {
            throw NookError(tr("chats.slack.refused", error))
        }
        return json
    }

    // MARK: Writing

    /// Whether Nook can write in the chat it shows as `name`: one of the conversations it reads from Slack.
    func canSend(name: String) -> Bool { isReady && conversation(name) != nil }

    /// What can go besides text: every kind of file (Slack keeps each as a file), and a poll, a place or a contact card
    /// as text. Slack has no polls of its own.
    var sends: Set<ChatOutgoing.Kind> { ChatOutgoing.Kind.everything }

    /// Sends what you typed to the chat Nook shows as `name`; as an answer to `replyTo` (a message's id in Nook) it goes
    /// in that message's thread and to the conversation too, so it shows there as an answer. The chat shows it at the
    /// next read, which comes at once.
    func send(text: String, to name: String, replyTo: String? = nil) async throws {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw NookError(tr("whatsapp.reply.empty")) }
        let (auth, conversation) = try target(name)
        let thread = replyTo.flatMap { threadTS(answering: $0, in: conversation, name: name) }
        // "@Name" of someone in the conversation goes as Slack's own tag, which Slack shows as their name.
        let tagged = ChatTags.replacing(in: body, people: tagPeople(name)) { "<@" + $0.id + ">" }
        _ = try await post("chat.postMessage", SlackData.postFields(channel: conversation.id, text: tagged, thread: thread), auth: auth)
        changed(conversation)
    }

    /// Sends a file (with its caption) as Slack's own app does: Slack gives an address for its bytes, they go there,
    /// and Slack then shares it in the conversation (in the thread of `replyTo` when it answers a message). A poll, a
    /// place or a contact card goes as text.
    func send(_ outgoing: ChatOutgoing, to name: String, replyTo: String? = nil) async throws {
        let file: ChatAttachment
        switch outgoing {
        case .file(let attachment): file = attachment
        case .poll, .location, .contact:
            try await send(text: outgoing.text, to: name, replyTo: replyTo)
            return
        }
        try await sendFiles([file], to: name, replyTo: replyTo)
    }

    /// Several files shared in one message (`ChatGrouping.anyFiles`), with the first file's caption above them, as
    /// Slack's own app shares a drop of several files: each one's bytes go to the address Slack gives for it, then
    /// Slack shares them all at once.
    func sendFiles(_ files: [ChatAttachment], to name: String, replyTo: String? = nil) async throws {
        guard let first = files.first else { return }
        let (auth, conversation) = try target(name)
        let thread = replyTo.flatMap { threadTS(answering: $0, in: conversation, name: name) }
        var uploaded: [(id: String, title: String)] = []
        for file in files {
            guard !file.tooLarge, let data = try? Data(contentsOf: file.url, options: .mappedIfSafe) else {
                throw NookError(tr("chat.compose.tooLarge", file.name))
            }
            let ticket = try await post("files.getUploadURLExternal", ["filename": file.name, "length": String(data.count)], auth: auth)
            guard let upload = SlackData.uploadTarget(ticket) else { throw NookError(tr("chat.compose.notSent")) }
            var request = Self.request(upload.url, auth: auth)
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue(file.mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue("Nook", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 120
            let (_, response) = try await ConnectorHTTP.session(timeout: request.timeoutInterval).data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 429 { throw NookError(tr("chats.slack.rateLimited"), kind: .rateLimited) }
            guard (200..<300).contains(code) else { throw NookError(tr("chats.slack.refused", "HTTP \(code)")) }
            uploaded.append((upload.file, file.name))
        }
        _ = try await post("files.completeUploadExternal", SlackData.completeFields(
            channel: conversation.id, files: uploaded, caption: first.caption, thread: thread), auth: auth)
        changed(conversation)
    }

    /// Puts your emoji on a message (its id in Nook) of the chat Nook shows as `name`, or takes it back when it is
    /// yours already (`mine`). Slack names its emoji; one Nook knows no name of cannot go.
    func react(_ emoji: String, to message: String, in name: String, mine: Bool) async throws {
        let (auth, conversation) = try target(name)
        guard let ts = SlackData.ts(of: message, conversation: conversation.id),
              let shortcode = SlackData.shortcode(emoji: emoji) else { throw NookError(tr("chat.react.notInApp", "Slack")) }
        let fields = ["channel": conversation.id, "timestamp": ts, "name": shortcode]
        if mine {
            _ = try await post("reactions.remove", fields, auth: auth, ignoring: ["no_reaction"])
        } else {
            _ = try await post("reactions.add", fields, auth: auth, ignoring: ["already_reacted"])
        }
        changed(conversation, ts: ts)
    }

    /// Changes the text of your message (its id in Nook) for everyone.
    func edit(_ message: String, in name: String, to text: String) async throws {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw NookError(tr("whatsapp.reply.empty")) }
        let (auth, conversation) = try target(name)
        guard let ts = SlackData.ts(of: message, conversation: conversation.id) else { throw NookError(tr("chat.compose.unsupported")) }
        _ = try await post("chat.update", ["channel": conversation.id, "ts": ts, "text": SlackData.escape(body)], auth: auth)
        changed(conversation, ts: ts)
    }

    /// Deletes your message (its id in Nook) for everyone; the next read drops it from the chat.
    func delete(_ message: String, in name: String) async throws {
        let (auth, conversation) = try target(name)
        guard let ts = SlackData.ts(of: message, conversation: conversation.id) else { throw NookError(tr("chat.compose.unsupported")) }
        // Deleted already (in Slack itself) is what was asked.
        _ = try await post("chat.delete", ["channel": conversation.id, "ts": ts], auth: auth, ignoring: ["message_not_found"])
        gone[conversation.id, default: []].append(message)
        changed(conversation)
    }

    /// Tells Slack you read the chat Nook shows as `name`, up to its newest message, so Slack no longer shows it unread.
    func markRead(name: String) async throws {
        let (auth, conversation) = try target(name)
        let latest = try await call("conversations.history", ["channel": conversation.id, "limit": "1"], auth: auth)
        // No message Slack knows: saying it was read would be untrue.
        guard let ts = SlackData.newestTS(latest) else { throw NookError(tr("chats.markReadInApp.nothing", "Slack", "Slack")) }
        _ = try await post("conversations.mark", ["channel": conversation.id, "ts": ts], auth: auth)
    }

    /// Marks the chat Nook shows as `name` unread in Slack, from its newest message from someone else (else its newest
    /// one), as Slack's own "Mark unread" does: the read cursor goes back to just before it.
    func markUnread(name: String) async throws {
        let (auth, conversation) = try target(name)
        let thread = ChatCaptureService.shared.loadedInbox.threads[ChatInbox.key(app: app, chat: name)]
        var newest = thread?.messages.last { !$0.isMine }.flatMap { SlackData.ts(of: $0.id, conversation: conversation.id) }
        if newest == nil {
            newest = SlackData.newestTS(try await call("conversations.history", ["channel": conversation.id, "limit": "1"], auth: auth))
        }
        guard let ts = newest.flatMap({ SlackData.ts(before: $0) }) else {
            throw NookError(tr("chats.markUnreadInApp.nothing", "Slack"))
        }
        _ = try await post("conversations.mark", ["channel": conversation.id, "ts": ts], auth: auth)
        changed(conversation)
    }

    /// What Slack is asked with, and the conversation behind the chat Nook shows as `name`.
    private func target(_ name: String) throws -> (SlackData.Auth, SlackData.Conversation) {
        guard let auth = Self.auth, let conversation = conversation(name) else { throw NookError(tr("chat.action.failed")) }
        return (auth, conversation)
    }

    /// The thread an answer to `id` (a message's id in Nook) goes in: the thread's first message's `ts`. Slack's threads
    /// are one level deep, so an answer to an answer goes in the same thread. Nil for a message Slack did not bring
    /// (one only its notification showed): the text then goes as a message of its own.
    private func threadTS(answering id: String, in conversation: SlackData.Conversation, name: String) -> String? {
        guard let ts = SlackData.ts(of: id, conversation: conversation.id) else { return nil }
        let answered = ChatCaptureService.shared.loadedInbox.threads[ChatInbox.key(app: app, chat: name)]?.messages.first { $0.id == id }
        return answered?.quote?.id.flatMap { SlackData.ts(of: $0, conversation: conversation.id) } ?? ts
    }

    // MARK: The live line

    /// Opens Slack's real-time line once Slack hands one out (`rtm.connect`), with the same sign-in as every call. A
    /// refusal or a line that cannot be opened is asked again after `liveRetryGap`, and reading goes on meanwhile.
    private func openLive(auth: SlackData.Auth) async {
        guard !live.isConnecting, liveRetry.map({ $0 <= Date() }) ?? true else { return }
        liveRetry = Date().addingTimeInterval(Self.liveRetryGap)
        guard let json = try? await call("rtm.connect", [:], auth: auth), let url = SlackData.liveURL(json),
              Self.auth == auth else { return }
        live.connect(url, headers: auth.headers.filter { $0.key == "Cookie" })
    }

    /// What the real-time line said: the conversation is read at its next turn, which comes at once.
    private func heard(_ event: SlackData.LiveEvent) {
        switch event {
        case .hello:
            liveRetry = nil
        case .changed(let id, let ts, let user):
            guard conversationByID[id] != nil else {
                // A conversation Nook does not know yet (a new direct message): the list is read again first.
                conversationsAt = nil
                liveTurn = true
                onChange()
                return
            }
            if let user, let conversation = conversationByID[id] {
                ChatTypingCenter.shared.stopped(chat: ChatInbox.key(app: app, chat: shownName(conversation)), person: user)
            }
            stale[id, default: []].formUnion(ts.map { [$0] } ?? [])
            active[id] = max(active[id] ?? 0, Date().timeIntervalSince1970)
            liveTurn = true
            onChange()
        case .deleted(let id, let ts):
            guard conversationByID[id] != nil else { return }
            let message = SlackData.messageID(conversation: id, ts: ts)
            if !(gone[id] ?? []).contains(message) { gone[id, default: []].append(message) }
            liveTurn = true
            onChange()
        case .typing(let id, let user):
            guard user != me, let conversation = conversationByID[id] else { return }
            ChatTypingCenter.shared.typing(chat: ChatInbox.key(app: app, chat: shownName(conversation)), person: user,
                                           name: conversation.isGroup ? users[user] ?? "" : "", seconds: SlackData.typingHold)
        case .read(let id, _):
            // Read (or marked unread) elsewhere: the next read asks where you stand, and the count follows at once.
            guard conversationByID[id] != nil else { return }
            countsDue = true
            liveTurn = true
            onChange()
        case .listChanged:
            conversationsAt = nil
            liveTurn = true
            onChange()
        case .goodbye, .other:
            break
        }
    }

    /// After a change from Nook: the conversation is read at once, with the message `ts` (one you changed) read again.
    private func changed(_ conversation: SlackData.Conversation, ts: String? = nil) {
        stale[conversation.id, default: []].formUnion(ts.map { [$0] } ?? [])
        active[conversation.id] = max(active[conversation.id] ?? 0, Date().timeIntervalSince1970)
        ChatCaptureService.shared.readSoon(app)
    }
}
