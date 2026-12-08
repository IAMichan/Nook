import Foundation

// What keeps the companion useful while the Mac is out of reach (docs/COMPANION.md, "When the Mac is out of reach"):
// the clock difference to the Mac, notifications that no longer ask for anything, actions from a notification that
// could not be delivered, and the last answer the phone saw, kept for the next launch. Foundation only, so the rules are
// tested on Linux; the phone keeps the files and the notification center.

/// How far the phone's clock is from the Mac's. The Mac refuses a request whose time is more than
/// `CompanionConstants.freshness` off; with `CompanionFeature.clock` it says its own time with that refusal
/// (`CompanionResponse.macTime`), and the phone adds the difference to the time of every later request to that Mac.
enum CompanionClock {
    /// The largest difference the phone takes over: a clock further off than a day is a broken clock, not a time zone.
    static let maxOffset: TimeInterval = 24 * 3600

    /// The difference to add to the phone's time, from the Mac's time in a refusal and the phone's when it came; capped
    /// at a day either way. Nil for a time that is not one.
    static func offset(macTime: Double, phoneTime: Double) -> TimeInterval? {
        guard macTime.isFinite, phoneTime.isFinite, macTime > 0 else { return nil }
        return clamp(macTime - phoneTime)
    }

    /// The time a request carries: the phone's own, moved by the offset (capped).
    static func sent(_ phoneTime: Double, offset: TimeInterval) -> Double { phoneTime + clamp(offset) }

    /// Whether a new offset differs enough from the one in use to be worth trying again at once. A refusal whose time
    /// moves the offset by only seconds means the problem is not the clock.
    static func changed(_ old: TimeInterval, _ new: TimeInterval) -> Bool { abs(old - new) >= 5 }

    private static func clamp(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return 0 }
        return max(-maxOffset, min(maxOffset, value))
    }
}

/// Which notifications on the phone ask for something that is no longer waiting: an approval or a question answered on
/// the Mac, or elsewhere. The phone removes them on every list it gets, so the Lock Screen does not keep asking.
enum DeliveredNotifications {
    /// One delivered notification: its identifier and what it carries under "nook" (`APNsPayload.make`,
    /// `RelayPushContent.userInfo`).
    struct Delivered: Equatable, Sendable {
        var id: String
        var session: String?
        var item: String?
        /// The pairing id of the Mac that sent it; nil from a Mac that predates it.
        var mac: String?

        init(id: String, session: String?, item: String?, mac: String?) {
            self.id = id; self.session = session; self.item = item; self.mac = mac
        }

        /// Reads the "nook" dictionary of a notification's user info.
        init(id: String, nook: [String: Any]?) {
            self.init(id: id, session: nook?["session"] as? String, item: nook?["item"] as? String, mac: nook?["mac"] as? String)
        }
    }

    /// The identifiers to remove: notifications of `mac` about an item that is not in `pending`. A notification that
    /// names no Mac is taken as `mac`'s only when `onlyMac` (the phone is paired with one Mac, so it can only be that
    /// one's). Notifications without an item (a finished turn) stay: they ask for nothing.
    static func stale(_ delivered: [Delivered], pending: Set<String>, mac: String, onlyMac: Bool) -> [String] {
        delivered.filter { note in
            guard let item = note.item, !pending.contains(item) else { return false }
            if let from = note.mac { return from == mac }
            return onlyMac
        }.map(\.id)
    }

    /// The ids of what waits on you in a list: approvals and questions.
    static func pending(_ sessions: [SessionDigest]) -> Set<String> { Set(sessions.flatMap { $0.items.map(\.id) }) }
}

/// What a notification's button could not deliver (the Mac was out of reach): a Deny or a Reply, kept a short while to
/// try again when the user taps "Couldn't reach your Mac" or comes back to the app. Each keeps its request id: the Mac
/// answers a repeat with its first answer (`CommandReceipts`), so trying twice never does it twice. An Allow is never
/// kept: allowing something later than you meant is not the same decision.
struct NotificationRetries: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var request: CompanionRequest
        /// The pairing id of the Mac it goes to (`PairedMac.id`).
        var mac: String
        /// When it failed (seconds since 1970).
        var queued: Double
        var id: String { request.id }
    }

    private(set) var entries: [Entry] = []

    static let maxEntries = 20
    /// An approval may wait on the Mac for long, but a Deny tapped a quarter of an hour ago is not a decision about now.
    static let lifetime: TimeInterval = 15 * 60

    /// Only a Deny and a message (Reply) are kept.
    static func keeps(_ request: CompanionRequest) -> Bool {
        switch request.op {
        case .send: return true
        case .decide: return request.allow != true
        default: return false
        }
    }

    /// False when it is not kept (an Allow, another kind, or the list is full).
    @discardableResult
    mutating func add(_ request: CompanionRequest, mac: String, now: Date) -> Bool {
        guard Self.keeps(request), entries.count < Self.maxEntries else { return false }
        guard !entries.contains(where: { $0.id == request.id }) else { return true }
        entries.append(Entry(request: request, mac: mac, queued: now.timeIntervalSince1970))
        return true
    }

    mutating func remove(_ id: String) { entries.removeAll { $0.id == id } }

    /// Drops what waited too long and returns it.
    @discardableResult
    mutating func expire(now: Date) -> [Entry] {
        let limit = now.timeIntervalSince1970 - Self.lifetime
        let old = entries.filter { $0.queued < limit }
        entries.removeAll { $0.queued < limit }
        return old
    }

    func waiting(for mac: String) -> [Entry] { entries.filter { $0.mac == mac } }
    var macs: [String] { Array(Set(entries.map(\.mac))).sorted() }
}

/// The last the phone saw of a Mac, kept for the next launch (`companion-cache-<id>.json` on the phone): the session
/// list with when the Mac answered it, what a new session can start with, the conversations of the last sessions that
/// were open, Nook's chats and the Chats tab's chats with the messages of the last ones that were open. So the app shows
/// them at once, marked as not live, also while the Mac cannot be reached at all, and an open session asks only for what
/// came after (`CompanionFeature.resume`).
struct CompanionCache: Codable, Equatable, Sendable {
    struct Timeline: Codable, Equatable, Sendable {
        var session: String
        var entries: [TimelineEntry]
        var saved: Double
    }

    /// The messages of one chat (a Nook chat or one of the Chats tab), as the phone saw them last.
    struct Lines<Line: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
        var chat: String
        var lines: [Line]
        var saved: Double
    }

    /// When the Mac answered the list (seconds since 1970); 0 when there is none.
    private(set) var saved: Double = 0
    private(set) var sessions: [SessionDigest] = []
    var launch: LaunchOptions?
    /// The most recently saved first.
    private(set) var timelines: [Timeline] = []
    /// Nook's own chats (the Nook tab), as settled: nothing kept reads as still being written.
    private(set) var conversations: [ChatDigest] = []
    /// The messages of the last Nook chats that were open, the most recently saved first.
    private(set) var chatLines: [Lines<ChatLine>] = []
    /// The Chats tab's chats, without who was typing.
    private(set) var inbox: [InboxChatDigest] = []
    /// The messages of the last chats of the Chats tab that were open, the most recently saved first.
    private(set) var inboxLines: [Lines<InboxLine>] = []

    static let maxTimelines = 5
    /// The newest entries of a conversation kept: enough to read on, and to resume from.
    static let maxEntries = 200
    /// How many chats keep their messages (each kind), and how many of the newest messages each.
    static let maxChats = 8
    static let maxLines = 200

    init() {}

    /// A cache written before chats were kept (or with a field this build does not know) still opens: what is
    /// missing starts empty, so an update never throws away the sessions the phone kept.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        saved = try c.decodeIfPresent(Double.self, forKey: .saved) ?? 0
        sessions = try c.decodeIfPresent([SessionDigest].self, forKey: .sessions) ?? []
        launch = try? c.decodeIfPresent(LaunchOptions.self, forKey: .launch)
        timelines = try c.decodeIfPresent([Timeline].self, forKey: .timelines) ?? []
        conversations = (try? c.decodeIfPresent([ChatDigest].self, forKey: .conversations)) ?? []
        chatLines = (try? c.decodeIfPresent([Lines<ChatLine>].self, forKey: .chatLines)) ?? []
        inbox = (try? c.decodeIfPresent([InboxChatDigest].self, forKey: .inbox)) ?? []
        inboxLines = (try? c.decodeIfPresent([Lines<InboxLine>].self, forKey: .inboxLines)) ?? []
    }

    var savedAt: Date? { saved > 0 ? Date(timeIntervalSince1970: saved) : nil }

    /// Keeps a list the Mac answered at `at`; an older one than what is kept changes nothing (false).
    @discardableResult
    mutating func record(sessions list: [SessionDigest], at: Date) -> Bool {
        guard at.timeIntervalSince1970 >= saved else { return false }
        saved = at.timeIntervalSince1970
        sessions = list
        return true
    }

    /// Keeps a session's conversation (its newest entries), as the most recent; the oldest kept one goes past the limit.
    /// An older copy than what is kept changes nothing (false).
    @discardableResult
    mutating func record(timeline entries: [TimelineEntry], session: String, at: Date) -> Bool {
        if let kept = timelines.first(where: { $0.session == session }), kept.saved > at.timeIntervalSince1970 { return false }
        timelines.removeAll { $0.session == session }
        guard !entries.isEmpty else { return true }
        timelines.insert(Timeline(session: session, entries: Array(entries.suffix(Self.maxEntries)), saved: at.timeIntervalSince1970), at: 0)
        if timelines.count > Self.maxTimelines { timelines.removeLast(timelines.count - Self.maxTimelines) }
        return true
    }

    func timeline(_ session: String) -> [TimelineEntry]? { timelines.first { $0.session == session }?.entries }

    /// Every kept conversation by session.
    var allTimelines: [String: [TimelineEntry]] {
        Dictionary(timelines.map { ($0.session, $0.entries) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Chats

    /// Keeps Nook's chats. What was being written when the phone saw it last is kept as settled: read later, while the
    /// Mac cannot be reached, a spinner would claim Nook is still at it.
    /// Returns false when nothing changed.
    @discardableResult
    mutating func record(conversations list: [ChatDigest]) -> Bool {
        let settled = list.map { chat -> ChatDigest in
            var chat = chat
            chat.busy = false
            return chat
        }
        guard settled != conversations else { return false }
        conversations = settled
        return true
    }

    /// Keeps the newest messages of a Nook chat, as the most recent; an answer that was still streaming is kept as it
    /// was, settled. The least recent chat goes past the limit.
    @discardableResult
    mutating func record(chatLines lines: [ChatLine], chat: String, at: Date) -> Bool {
        let settled = lines.map { line -> ChatLine in
            var line = line
            line.streaming = false
            line.status = ""
            return line
        }
        return Self.keep(settled, chat: chat, at: at, in: &chatLines)
    }

    /// Keeps the Chats tab's chats, without who was typing (that is never true later).
    @discardableResult
    mutating func record(inbox list: [InboxChatDigest]) -> Bool {
        let settled = list.map { chat -> InboxChatDigest in
            var chat = chat
            chat.typing = nil
            return chat
        }
        guard settled != inbox else { return false }
        inbox = settled
        return true
    }

    /// Keeps the newest messages of a chat of the Chats tab, as the most recent.
    @discardableResult
    mutating func record(inboxLines lines: [InboxLine], chat: String, at: Date) -> Bool {
        Self.keep(lines, chat: chat, at: at, in: &inboxLines)
    }

    /// Every kept Nook chat's messages by chat.
    var allChatLines: [String: [ChatLine]] {
        Dictionary(chatLines.map { ($0.chat, $0.lines) }, uniquingKeysWith: { first, _ in first })
    }

    /// Every kept chat's messages of the Chats tab by chat.
    var allInboxLines: [String: [InboxLine]] {
        Dictionary(inboxLines.map { ($0.chat, $0.lines) }, uniquingKeysWith: { first, _ in first })
    }

    private static func keep<Line>(_ lines: [Line], chat: String, at: Date, in kept: inout [Lines<Line>]) -> Bool {
        if let old = kept.first(where: { $0.chat == chat }) {
            if old.saved > at.timeIntervalSince1970 { return false }
            if old.lines == Array(lines.suffix(maxLines)) { return false }
        }
        kept.removeAll { $0.chat == chat }
        guard !lines.isEmpty else { return true }
        kept.insert(Lines(chat: chat, lines: Array(lines.suffix(maxLines)), saved: at.timeIntervalSince1970), at: 0)
        if kept.count > maxChats { kept.removeLast(kept.count - maxChats) }
        return true
    }
}

extension TimelineDelta {
    /// What the Mac answers a `watch` that names the last entry the phone has (`CompanionFeature.resume`): the entries
    /// from that one on, after the entry before it, so the phone's last entry (an answer that was still being written)
    /// is replaced too. Nil when the Mac does not have that entry, or it is the first: then the whole conversation goes.
    static func resume(_ entries: [TimelineEntry], from last: String?) -> (after: String, entries: [TimelineEntry])? {
        guard let last, let index = entries.lastIndex(where: { $0.id == last }), index > 0 else { return nil }
        return (entries[index - 1].id, Array(entries[index...]))
    }
}

/// Whether the Mac may leave out a push for a phone: it is connected live and in front (`CompanionFeature.foreground`),
/// so what the push would say is already on its screen. Only while the phone was heard from lately: a phone that went
/// away without saying so (a dropped connection, a phone put in a pocket) gets its pushes again.
enum ForegroundPolicy {
    /// The phone pings every `CompanionTiming.pingEvery` while in front; twice that without a word and it counts as gone.
    static let heardWithin: TimeInterval = CompanionTiming.pingEvery * 2

    static func skipsPush(live: Bool, foreground: Bool?, lastHeard: Date, now: Date) -> Bool {
        live && foreground == true && now.timeIntervalSince(lastHeard) <= heardWithin
    }
}

/// Approvals and questions answered on the phone, hidden from its lists at the tap, before the Mac confirms: the next
/// one, or the session back at work, shows at once. For `window` seconds a list from the Mac that still holds one (an
/// update made just before the Mac took the answer) does not bring it back; the phone unsettles it when the Mac could
/// not take the answer.
struct SettledItems: Sendable {
    static let window: TimeInterval = 15
    private(set) var answered: [String: Date] = [:]

    mutating func settle(_ item: String, at now: Date) { answered[item] = now }

    /// False when the item was not settled (or the window had already passed).
    @discardableResult
    mutating func unsettle(_ item: String) -> Bool { answered.removeValue(forKey: item) != nil }

    /// `list` without the items answered in the last `window` seconds. A session left with nothing to ask reads as
    /// working again, as on the Mac once the answer is in.
    mutating func hiding(_ list: [SessionDigest], now: Date) -> [SessionDigest] {
        guard !answered.isEmpty else { return list }
        answered = answered.filter { now.timeIntervalSince($0.value) < Self.window }
        guard !answered.isEmpty else { return list }
        let answered = answered
        return list.map { session in
            guard session.items.contains(where: { answered[$0.id] != nil }) else { return session }
            var copy = session
            copy.items.removeAll { answered[$0.id] != nil }
            if copy.items.isEmpty, ["approval", "input"].contains(copy.attention) { copy.attention = "working" }
            return copy
        }
    }
}

/// Whether the Mac sends a live update to a phone now, by what still waits on that phone's connection (bytes sent that
/// the network did not take yet). Every live update says the whole state or the change since the last one sent, so an
/// update held back loses nothing: the next one carries everything that changed meanwhile. A connection that keeps that
/// much waiting for `patience`, or far more than any update needs, is dead or stuck: it is dropped, and the phone
/// connects again and starts from a fresh snapshot.
enum StreamBackpressure {
    enum Verdict: Equatable { case send, wait, drop }

    /// More than this waiting and live updates wait.
    static let waitAbove = 256 * 1024
    /// More than this waiting and the connection goes.
    static let dropAbove = 32 * 1024 * 1024
    /// How long a connection may keep more than `waitAbove` waiting.
    static let patience: TimeInterval = 120

    /// `heldSince`: when this connection first had to wait, nil while it keeps up.
    static func verdict(pending: Int, heldSince: Date?, now: Date = Date()) -> Verdict {
        if pending > dropAbove { return .drop }
        guard pending > waitAbove else { return .send }
        if let heldSince, now.timeIntervalSince(heldSince) > patience { return .drop }
        return .wait
    }
}

/// How far this phone's clock is from each Mac's (`CompanionClock`), by the Mac's pairing id: added to the time of every
/// request to that Mac (`CompanionChannel.frame`). Learned from a `stale` refusal that says the Mac's time.
enum ClockOffsets {
    /// Where a learned offset is noted: the phone's log on the iPhone, the Mac's when it connects to a Nook computer.
    nonisolated(unsafe) static var log: CompanionDiagnosticsLog?
    private static let lock = NSLock()
    private static var cache: [String: TimeInterval] = [:]

    private static func defaultsKey(_ mac: String) -> String { "companion.clockOffset." + mac }

    static func offset(for mac: String) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if let value = cache[mac] { return value }
        let value = UserDefaults.standard.double(forKey: defaultsKey(mac))
        cache[mac] = value
        return value
    }

    /// Takes in the Mac's time from a `stale` refusal (`CompanionFeature.clock`). True when the offset moved enough that
    /// trying again at once can help; false for any other answer, or when the clock was not the problem.
    @discardableResult
    static func learn(from response: CompanionResponse, mac: String, now: Date = Date()) -> Bool {
        guard response.error == .stale, let macTime = response.macTime,
              let next = CompanionClock.offset(macTime: macTime, phoneTime: now.timeIntervalSince1970),
              CompanionClock.changed(offset(for: mac), next) else { return false }
        lock.lock()
        cache[mac] = next
        lock.unlock()
        UserDefaults.standard.set(next, forKey: defaultsKey(mac))
        log?.record("clock", ["offset": String(Int(next))])
        return true
    }

    static func forget(_ mac: String) {
        lock.lock()
        cache[mac] = nil
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: defaultsKey(mac))
    }
}
