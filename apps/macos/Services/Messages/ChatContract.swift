// What every chat app promises in the Chats tab: one list of what Nook can do in a chat, one set of checks before any
// action goes to the app, one name per action in the audit log, and one way to wait after a failed read. Each app's
// bridge only translates; these rules hold for all of them (`docs/INTEGRATIONS.md`). Foundation only, so it is tested
// anywhere.
import Foundation

/// What Nook can do in a chat: one list for every app, so the Chats tab offers the same things everywhere, each as far
/// as the app's own service lets Nook do it. The same list also decides what an action may do (`ChatAction.refusal`),
/// so a button and the action behind it never disagree.
struct ChatAbilities: Equatable {
    /// Text goes to the chat (else it is copied for the app).
    var send = false
    /// What can go besides text.
    var sends: Set<ChatOutgoing.Kind> = []
    /// An answer quotes the message it answers.
    var reply = false
    var react = false
    /// Your own messages can be changed and deleted for everyone.
    var edit = false
    var delete = false
    /// "Mark as read in <app>" tells the app itself, instead of opening it.
    var markRead = false
    /// "Mark as unread" also marks the chat unread in its app, so it waits there too (else in Nook only).
    var markUnread = false
    /// The chat can be pinned, muted and archived in its app; `pinned` and `muted` say where it stands.
    var pin = false
    var mute = false
    var archive = false
    /// The whole chat can be deleted in its app, for you alone (a group you also leave, as the app itself does).
    var deleteChat = false
    var pinned = false
    var muted = false
    /// A poll in the chat can be voted on from Nook.
    var vote = false
    /// "Delete for me" also deletes the message in the app itself, for you on all your devices (else only in Nook).
    var deleteForMe = false
    /// How long after sending your message its app still lets it be changed, and deleted for everyone (WhatsApp 15
    /// minutes and two days, Signal a day); nil: any time. As Beeper reads it from each chat's room features, so Nook
    /// stops offering what the app would refuse.
    var editFor: TimeInterval? = nil
    var deleteFor: TimeInterval? = nil
    /// The longest text its app takes; nil when Nook knows no limit.
    var maxText: Int? = nil

    /// Your message sent at `sent` can still be changed in its app. A message without a known time is left to the app.
    func canEdit(sentAt sent: Date?, now: Date = Date()) -> Bool {
        edit && Self.within(sent, editFor, now: now)
    }

    /// Your message sent at `sent` can still be deleted for everyone in its app.
    func canDelete(sentAt sent: Date?, now: Date = Date()) -> Bool {
        delete && Self.within(sent, deleteFor, now: now)
    }

    /// A message sent at `sent` is still within `limit`; one without a known time or limit always is.
    static func within(_ sent: Date?, _ limit: TimeInterval?, now: Date = Date()) -> Bool {
        guard let sent, let limit else { return true }
        return now.timeIntervalSince(sent) <= limit
    }

    /// Whether the chat's app takes this action from Nook.
    func allows(_ action: ChatAction) -> Bool {
        switch action {
        case .send: return send
        case .sendItem(let kind): return send && sends.contains(kind)
        case .react: return react
        case .edit: return edit
        case .delete: return delete
        case .markRead: return markRead
        case .markUnread: return markUnread
        case .pin: return pin
        case .mute: return mute
        case .archive: return archive
        case .deleteChat: return deleteChat
        case .vote: return vote
        }
    }
}

/// The limits of the apps Nook links itself, as their mautrix connectors state them in their room features: the same
/// numbers the chat helper passes for its chats (`ChatServiceData.features`).
enum ChatLimits {
    /// WhatsApp lets your message be changed for 15 minutes and deleted for everyone for two days.
    static let whatsAppEdit: TimeInterval = 15 * 60
    static let whatsAppDelete: TimeInterval = 2 * 24 * 3600
    /// Telegram takes at most 4096 characters in one message.
    static let telegramText = 4096
}

/// One thing you do in a chat from Nook, always after your own click or Return. Every app goes through the same steps
/// (`AppModel.runInChat`): the checks here, then the app's bridge, then the chat is read again from its app and the
/// action is logged under one name, whichever app it went to.
enum ChatAction: Equatable {
    case send
    case sendItem(ChatOutgoing.Kind)
    case react
    case edit
    case delete
    case markRead
    case markUnread
    case pin
    case mute
    case archive
    case deleteChat
    case vote

    /// Why an action cannot go, the same for every app; nil when it can.
    enum Refusal: String, Equatable {
        /// The chat's app does not take it from Nook.
        case unsupported = "chat.compose.unsupported"
        /// No text to send, or to change a message into.
        case empty = "whatsapp.reply.empty"
        /// Only your own messages can be changed or deleted for everyone.
        case notMine = "chat.action.notMine"
        /// The app's time to change or delete it for everyone has passed (`ChatAbilities.editFor`, `deleteFor`).
        case tooOld = "chat.action.tooOld"
        /// Longer than the app takes (`ChatAbilities.maxText`).
        case tooLong = "chat.action.tooLong"

        /// The sentence the chat shows, with the app's name and its limit where the sentence names them.
        func message(app: String, abilities: ChatAbilities) -> String {
            switch self {
            case .tooOld: return tr(rawValue, app)
            case .tooLong: return tr(rawValue, abilities.maxText ?? 0)
            case .unsupported, .empty, .notMine: return tr(rawValue)
            }
        }
    }

    /// The name in the audit log (`nook.sqlite`), the same for every app: which app it went to is in the entry itself.
    var auditTool: String {
        switch self {
        case .send, .sendItem: return "chat_send"
        case .react: return "chat_react"
        case .edit: return "chat_edit"
        case .delete: return "chat_delete"
        case .markRead: return "chat_mark_read"
        case .markUnread: return "chat_mark_unread"
        case .pin: return "chat_pin"
        case .mute: return "chat_mute"
        case .archive: return "chat_archive"
        case .deleteChat: return "chat_delete_chat"
        case .vote: return "chat_vote"
        }
    }

    /// What has to hold before the action goes to any app: the app takes it, there is text where text is sent, and a
    /// message changed or deleted for everyone is yours, still within the app's time for it, and text fits the app.
    /// `text` is what is sent or the new text; `fromMe` whether the message acted on is yours, `sentAt` when it was sent.
    func refusal(_ abilities: ChatAbilities, text: String? = nil, fromMe: Bool = true, sentAt: Date? = nil,
                 now: Date = Date()) -> Refusal? {
        guard abilities.allows(self) else { return .unsupported }
        switch self {
        case .send, .edit:
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return .empty }
            // The app counts UTF-16 units as the bridges do (WhatsApp, Telegram 4096).
            if let max = abilities.maxText, trimmed.utf16.count > max { return .tooLong }
        default:
            break
        }
        switch self {
        case .edit:
            if !fromMe { return .notMine }
            if !abilities.canEdit(sentAt: sentAt, now: now) { return .tooOld }
        case .delete:
            if !fromMe { return .notMine }
            if !abilities.canDelete(sentAt: sentAt, now: now) { return .tooOld }
        default:
            break
        }
        return nil
    }
}

/// Where a linked chat app's account stands, the same for every app in Settings › Chats (`ChatLinkedAccountRow`):
/// reading, switched off in Nook, failing for a passing reason (the service busy, no network), or signed out, which only
/// signing in again mends.
enum ChatAccountHealth: Equatable {
    case working
    case off
    case failing(String)
    case signedOut(String)

    /// `collecting`: chats are collected at all; `shown`: this app's chats are on; `problem`: why its last read failed;
    /// `signedOut`: that failure was a lost sign-in.
    static func of(collecting: Bool, shown: Bool, problem: String?, signedOut: Bool) -> ChatAccountHealth {
        if let problem { return signedOut ? .signedOut(problem) : .failing(problem) }
        return collecting && shown ? .working : .off
    }

    /// The account's line under its name: what is wrong when something is, else `working` (or `off`).
    func detail(working: String, off: String) -> String {
        switch self {
        case .working: return working
        case .off: return off
        case .failing(let why), .signedOut(let why): return why
        }
    }

    var isProblem: Bool {
        switch self {
        case .failing, .signedOut: return true
        case .working, .off: return false
        }
    }
}

/// How long a chat app's bridge waits after a read failed, the same for every app: a minute (or its own interval when
/// that is longer), then twice as long after each failure in a row, up to a quarter of an hour. A service that refuses
/// (a lost sign-in, a rate limit, no network) is then asked a few times an hour instead of every minute, and a read that
/// works again starts over.
///
/// A database on this Mac (Messages, WhatsApp on this Mac) that failed for a passing reason (the app held its lock, or
/// was writing the moment Nook read) starts at a few seconds instead: there is no service to spare, and a minute's wait
/// is a minute a new message does not show. Without Full Disk Access (`local` false) it waits as any other.
enum ChatBackoff {
    static let first: TimeInterval = 60
    /// The first wait of a bridge that reads a database on this Mac, after a passing failure.
    static let firstLocal: TimeInterval = 5
    static let longest: TimeInterval = 15 * 60

    static func delay(interval: TimeInterval, failures: Int, local: Bool = false) -> TimeInterval {
        let start = max(interval, local ? firstLocal : first)
        let doublings = Double(min(max(failures, 1) - 1, 16))
        return min(start * pow(2, doublings), max(longest, start))
    }
}

/// The quick reads a bridge owes after one of its app's notifications (or a message sent from Nook), the same for every
/// app: the app's server can list a message seconds after its phone or Mac showed the notification, and a bridge that
/// otherwise reads once a minute (Slack, Teams, Mail) or less (WhatsApp through the phone) would leave the message out
/// of the Chats tab until then. It reads at once and again after a growing gap, until a read brings a message new to
/// the inbox (`caughtUp`) or the gaps run out, about two minutes after the last notification.
struct ChatCatchUp {
    /// The wait before each read that follows the first one (2 s, 5 s, 10 s, 15 s, 25 s, 40 s, 60 s, 90 s, 120 s).
    static let gaps: [TimeInterval] = [2, 3, 5, 5, 10, 15, 20, 30, 30]
    /// A message dated this long before the notification still counts as the one it told of: the app's server dates a
    /// message when it was sent, a little before the notification showed, and a clock may be off.
    static let slack: TimeInterval = 300

    private struct Owed: Equatable {
        var since: Date
        var step: Int
    }
    /// By `ChatBridge.bridgeID`.
    private var owed: [String: Owed] = [:]

    /// A notification (or a send) at `date` says this bridge has something new: it reads at once, and the gaps start over.
    mutating func expect(_ bridge: String, at date: Date) {
        let since = owed[bridge].map { min($0.since, date) } ?? date
        owed[bridge] = Owed(since: since, step: 0)
    }

    func isOwed(_ bridge: String) -> Bool { owed[bridge] != nil }

    /// The read starting now: the wait before the next quick one, or nil when the bridge owes none (it then waits its
    /// own interval). Each call takes one step.
    mutating func next(_ bridge: String) -> TimeInterval? {
        guard var entry = owed[bridge] else { return nil }
        guard entry.step < Self.gaps.count else {
            owed[bridge] = nil
            return nil
        }
        let gap = Self.gaps[entry.step]
        entry.step += 1
        owed[bridge] = entry
        return gap
    }

    /// A read of this bridge brought these new messages: one dated around or after what it waited for ends the quick reads.
    mutating func read(_ bridge: String, brought dates: [Date]) {
        guard let entry = owed[bridge] else { return }
        let from = entry.since.addingTimeInterval(-Self.slack)
        if dates.contains(where: { $0 >= from }) { owed[bridge] = nil }
    }

    mutating func forget(_ bridge: String) { owed[bridge] = nil }

    mutating func reset() { owed = [:] }
}
