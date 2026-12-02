import Foundation

// What Nook on the Apple Watch and Nook Companion on the iPhone say to each other (docs/COMPANION.md › Apple Watch).
// The watch holds no pairing key: it hands the iPhone a `CompanionRequest` over WatchConnectivity, the iPhone sends it to
// the Mac the way it sends its own (sealed, over the best route, through its outbox) and hands back the answer, cut down
// to what a watch shows (`WatchLink.trim`). Foundation only, so the Mac's tests check it (`PhoneCoreTests`).

enum WatchLink {
    /// The key of the iPhone's last list in the application context (`WatchSnapshot`).
    static let snapshotKey = "snapshot"

    /// What the watch may ask the iPhone to send: reading what needs you, deciding, answering, writing to a session, Nook
    /// and a chat, and stopping a turn. Anything else stays on the iPhone and the Mac.
    static let allowedOps: Set<CompanionOp> = [
        .list, .decide, .answer, .send, .stop, .timeline,
        .chats, .chat, .ask, .inbox, .inboxChat, .inboxSend, .inboxMark,
    ]

    /// What the watch wrote: it goes through the iPhone's outbox, so it waits there while the Mac is out of reach.
    static let writes: Set<CompanionOp> = [.send, .ask, .inboxSend]

    /// What a watch message may weigh: WatchConnectivity refuses a message much larger than 64 KB.
    static let maxMessage = 60 * 1024

    // The most of each list and text that goes to the watch: what fits on its screen in a few turns of the crown.
    static let timelineEntries = 24
    static let chatLines = 20
    static let inboxLines = 24
    static let listChats = 20
    static let textLimit = 900
    static let detailLimit = 500

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        CompanionWire.pack(try JSONEncoder().encode(value), compress: CompanionWire.available)
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try JSONDecoder().decode(type, from: try CompanionWire.unpack(data))
    }

    /// The answer as the watch gets it: the recent end of each list, long texts cut, and what the watch never shows left
    /// out (step output, pictures, previews, read receipts).
    static func trim(_ response: CompanionResponse) -> CompanionResponse {
        var trimmed = CompanionResponse(id: response.id, ok: response.ok, error: response.error, macName: response.macName,
                                        sessions: response.sessions?.map(trim), message: response.message)
        trimmed.created = response.created
        trimmed.timeline = response.timeline.map { entries in
            entries.suffix(timelineEntries).map { entry in
                var entry = entry
                entry.text = clip(entry.text, textLimit)
                entry.output = nil
                return entry
            }
        }
        trimmed.conversations = response.conversations.map { Array($0.prefix(listChats)).map(trim) }
        trimmed.messages = response.messages.map { lines in
            lines.suffix(chatLines).map { line in
                var line = line
                line.text = clip(line.text, textLimit * 2)
                return line
            }
        }
        trimmed.inbox = response.inbox.map { chats in
            chats.filter { ($0.kind ?? "chats") == "chats" }.prefix(listChats).map(trim)
        }
        trimmed.inboxLines = response.inboxLines.map { lines in
            lines.suffix(inboxLines).map { line in
                var line = line
                line.text = clip(line.text, textLimit)
                line.readers = nil
                line.quoteText = line.quoteText.map { clip($0, 120) }
                line.poll = nil
                return line
            }
        }
        return trimmed
    }

    static func trim(_ session: SessionDigest) -> SessionDigest {
        var session = session
        session.excerpt = clip(session.excerpt, detailLimit)
        session.items = session.items.map { item in
            var item = item
            item.detail = clip(item.detail, detailLimit)
            item.optionPreviews = nil
            return item
        }
        session.queued = nil
        session.controls = nil
        session.nextPrompt = nil
        return session
    }

    private static func trim(_ chat: ChatDigest) -> ChatDigest {
        var chat = chat
        chat.preview = clip(chat.preview, 200)
        chat.suggestion = nil
        chat.queued = nil
        return chat
    }

    private static func trim(_ chat: InboxChatDigest) -> InboxChatDigest {
        var chat = chat
        chat.preview = clip(chat.preview, 200)
        chat.suggestion = nil
        chat.typing = nil
        return chat
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

/// The iPhone's answer to one watch request.
struct WatchReply: Codable, Equatable, Sendable {
    enum Problem: String, Codable, Sendable {
        /// The iPhone is not paired with a computer.
        case unpaired
        /// The computer could not be reached; nothing waits.
        case unreachable
        /// The computer said no; `response` says why when it answered.
        case refused
        /// Not something the watch may ask (`WatchLink.allowedOps`).
        case notAllowed
    }

    /// The computer's answer, cut for the watch.
    var response: CompanionResponse?
    var problem: Problem?
    /// What the watch wrote waits in the iPhone's outbox and goes as soon as the computer can be reached.
    var waiting: Bool = false
}

/// What the iPhone last knew, kept in the watch's application context, so the watch shows it at once (also while the
/// iPhone is out of reach) and says how old it is.
struct WatchSnapshot: Codable, Equatable, Sendable {
    var paired: Bool
    var macName: String
    var connected: Bool
    var sessions: [SessionDigest]
    var updated: Double
}

/// The order the watch lists sessions in: what needs you first, then what works, then the rest, each newest first; the
/// archived and snoozed ones left out.
enum WatchSessions {
    static func needsYou(_ session: SessionDigest) -> Bool {
        !session.items.isEmpty || ["approval", "input", "failed", "limited"].contains(session.attention)
    }

    static func ordered(_ sessions: [SessionDigest], now: Date = Date()) -> [SessionDigest] {
        sessions
            .filter { $0.settled != true && ($0.snoozedUntil ?? 0) <= now.timeIntervalSince1970 }
            .sorted { a, b in
                let ra = rank(a), rb = rank(b)
                return ra != rb ? ra < rb : a.updated > b.updated
            }
    }

    private static func rank(_ session: SessionDigest) -> Int {
        if needsYou(session) { return 0 }
        if session.attention == "working" { return 1 }
        return 2
    }
}

extension WatchGlance {
    /// The glance of a list as the watch shows it (`WatchSessions.ordered`).
    init(sessions: [SessionDigest], connected: Bool, updated: Double, now: Date = Date()) {
        let listed = WatchSessions.ordered(sessions, now: now)
        let waiting = listed.filter(WatchSessions.needsYou)
        self.init(waiting: waiting.count, first: waiting.first.map { $0.items.first?.title ?? $0.title },
                  working: listed.filter { $0.attention == "working" }.count, connected: connected, updated: updated)
    }
}
