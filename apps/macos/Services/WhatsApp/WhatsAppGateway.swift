// WhatsApp through a local gateway (GOWA or OpenWA) on this Mac: the messages, the conversations kept in memory, and
// what the gateways send and answer. Pure Foundation (and CryptoKit for the webhook's signature), tested without the app
// in Tests/NookTests/WhatsAppTests.swift. No message text parsed here is ever written to disk or to a log; only poll
// votes (`WAPollStore`) and the ticks of your own messages (`WAReceiptStore`) are kept, by message id.
//
// Adapted from open-source code under the MIT License, Copyright (c) 2026 Louis Raillé (see THIRD-PARTY-NOTICES.md). The gateway field names come from their docs:
//   GOWA   — github.com/aldinokemal/go-whatsapp-web-multidevice (docs/webhook-payload.md, docs/openapi.yaml)
//   OpenWA — github.com/rmyndharis/OpenWA (docs/06-api-specification.md)

import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// One chat as the gateway lists it.
struct WAChatInfo: Equatable, Sendable {
    var jid: String
    var name: String
    var last: Date
    /// How many messages WhatsApp itself counts unread, when the gateway says (OpenWA); 0 when it does not.
    var unread: Int = 0
    /// Whether the chat is pinned on the phone, when the gateway says (OpenWA); nil when it does not.
    var pinned: Bool? = nil
    /// Whether the chat is muted on the phone, when the gateway says (OpenWA); nil when it does not.
    var muted: Bool? = nil

    /// The chat list as the gateway gives it again, with the names it already learned: GOWA lists every group as
    /// "Group 1203…", so a group named earlier keeps its name instead of falling back to its id until it is named again.
    static func keepingNames(_ chats: [WAChatInfo], from previous: [WAChatInfo]) -> [WAChatInfo] {
        var learned: [String: String] = [:]
        for chat in previous where learned[chat.jid] == nil && !WAJID.isPlaceholderName(chat.name, for: chat.jid) {
            learned[chat.jid] = chat.name
        }
        return chats.map { chat in
            guard WAJID.isPlaceholderName(chat.name, for: chat.jid), let name = learned[chat.jid] else { return chat }
            var named = chat
            named.name = name
            return named
        }
    }
}

/// What a message holds besides text: a label is shown, and the file itself is only fetched when the notch card shows it
/// (a photo, a video, a document) or you open it.
enum WAMedia: Equatable, Sendable {
    case none
    case image
    case video
    /// A short silent video WhatsApp loops: a GIF.
    case gif
    case audio(seconds: Int?)
    case voice(seconds: Int?)
    case document(name: String?)
    case sticker
    case location
    case contact
    case other
}

/// How far your own message got: the same ticks every chat app shows (see ChatReceipts.swift).
typealias WAReceipt = ChatReceipt

struct WAMessage: Identifiable, Equatable, Sendable {
    var id: String
    /// The conversation: a person (…@s.whatsapp.net, …@lid, …@c.us) or a group (…@g.us).
    var chat: String
    /// Who wrote it (in a group, the member; in a private chat, the chat itself).
    var sender: String
    var senderName: String
    var text: String
    var media: WAMedia = .none
    var date: Date
    var fromMe: Bool = false
    /// The message mentions this account (only meaningful in groups).
    var mentionsMe: Bool = false
    /// Set by the gateway when the chat name came with the message.
    var chatName: String? = nil
    /// Your own message's ticks; nil when they are unknown (someone else's message, or older history the gateway
    /// keeps no status for).
    var receipt: WAReceipt? = nil
    /// In a group, your own message per member who answered (by the id the gateway named them with): who has it, who
    /// read it, and when. A group's ticks wait for every member; this says who is there already.
    var readers: [String: ChatReader] = [:]
    /// The message this one answers (WhatsApp's "reply"), when the gateway says.
    var replyTo: String? = nil
    /// The answered message's text as the gateway quotes it, for when Nook does not keep that message.
    var quotedText: String? = nil
    /// The emoji people put on it, one per person.
    var reactions: [WAReaction] = []
    /// A poll this message asks, with everyone's votes so far.
    var poll: WAPoll? = nil
    /// A vote on a poll: not shown as a message of its own, it moves that poll's counts.
    var pollVote: WAPollVote? = nil
    /// Changed after it was sent (by you from Nook, or by whoever wrote it on their phone).
    var edited = false
    /// Deleted for everyone: it keeps its place in the chat (`withdrawn()`).
    var deleted = false
    /// People came into the group or went out of it, by their JIDs (`ChatMembership.me` for you): no message of its own,
    /// a line in the chat once they are named (`WhatsAppExport.message`). Never counts as new.
    var membership: ChatMembership? = nil
    /// The group itself changed (a new name, description, setting, admin), people by their JIDs: a line like
    /// `membership`.
    var groupChange: ChatGroupChange? = nil

    /// What stays of it once it was deleted for everyone: someone else's keeps what it said, as for every chat app
    /// (`InboxMessage.withdrawn()`); your own keeps nothing of it.
    func withdrawn() -> WAMessage {
        var gone = self
        gone.deleted = true
        gone.mentionsMe = false
        guard fromMe else { return gone }
        gone.edited = false
        gone.text = ""
        gone.media = .none
        gone.poll = nil
        gone.reactions = []
        gone.replyTo = nil
        gone.quotedText = nil
        gone.mentionsMe = false
        return gone
    }

    /// Nothing to show: no text, no attachment, no poll (a reaction or another protocol message the gateway passed on
    /// as a message). It never becomes a bubble of its own.
    var isBlank: Bool {
        !deleted && ChatFormat.isBlank(text) && media == .none && poll == nil && pollVote == nil && membership == nil && groupChange == nil
    }

    /// A change to group `chat` itself as a line in it: `by` and `people` by their JIDs, yours as `ChatMembership.me`.
    /// Its id comes from what it says, so the same change delivered twice is one line.
    static func groupChange(chat: String, _ kind: ChatGroupChange.Kind, by: String?, text: String? = nil,
                            people: [String] = [], date: Date, me: String?) -> WAMessage {
        func mine(_ jid: String) -> String { me.map { WAJID.sameUser(jid, $0) } == true ? ChatMembership.me : WAJID.normalized(jid) }
        let change = ChatGroupChange(kind, by: by.map(mine), text: text, people: people.map(mine))
        let who = change.people.sorted().joined(separator: ",")
        let id = "group-\(Int(date.timeIntervalSince1970))-\(kind.rawValue)-\(who)-\((text ?? "").unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) ^ $1.value })"
        var message = WAMessage(id: id, chat: chat, sender: by.map(WAJID.normalized) ?? chat, senderName: "", text: "", date: date,
                                fromMe: change.by == ChatMembership.me)
        message.groupChange = change
        return message
    }

    /// A change in who is in group `chat` as a line in it: `by` and `people` by their JIDs, yours as
    /// `ChatMembership.me`. Its id comes from what it says, so the same change delivered twice is one line.
    static func membership(chat: String, _ change: ChatMembership.Change, by: String?, people: [String], date: Date,
                           me: String?) -> WAMessage {
        func mine(_ jid: String) -> String { me.map { WAJID.sameUser(jid, $0) } == true ? ChatMembership.me : WAJID.normalized(jid) }
        let membership = ChatMembership(change, by: by.map(mine), people: people.map(mine))
        let who = membership.people.map { $0 == ChatMembership.me ? "me" : $0 }.sorted().joined(separator: ",")
        let id = "membership-\(Int(date.timeIntervalSince1970))-\(membership.change.rawValue)-\(who)"
        var message = WAMessage(id: id, chat: chat, sender: by.map(WAJID.normalized) ?? chat, senderName: "", text: "", date: date,
                                fromMe: membership.by == ChatMembership.me)
        message.membership = membership
        return message
    }
}

/// A WhatsApp poll: its question and options, and who chose what (one choice per person; a new vote replaces theirs).
struct WAPoll: Equatable, Sendable {
    var question: String
    var options: [String]
    var multiple: Bool = false
    /// Each voter's choice, by their JID; your own under `WAPoll.me`.
    var votes: [String: [String]] = [:]
    /// False when Nook did not see the poll come in live (see `WAPollLedger`): votes cast before it knew of the poll are
    /// not known, so its counts may be short.
    var counted = true

    static let me = "\u{1}me"

    /// The poll as every chat shows it: each option with how many chose it, whether you did, and who did by `name`
    /// (you as "You", first).
    func chatPoll(name: (String) -> String) -> ChatPoll {
        let mine = votes[Self.me] ?? []
        return ChatPoll(question: question, options: options.map { option in
            // Names alphabetically, then the ones known only by their number.
            let others = votes.filter { $0.key != Self.me && $0.value.contains(option) }.map { name($0.key) }
                .sorted { a, b in
                    let (aNumber, bNumber) = (a.hasPrefix("+"), b.hasPrefix("+"))
                    return aNumber != bNumber ? bNumber : a.localizedStandardCompare(b) == .orderedAscending
                }
            let voters = (mine.contains(option) ? [tr("chat.poll.you")] : []) + others
            return ChatPoll.Option(text: option, votes: voters.count, chosen: mine.contains(option), voters: voters)
        }, multiple: multiple, unknownCounts: counted ? nil : true)
    }

    /// The poll with voters named by their number, where no chat is at hand to name them.
    var chatPoll: ChatPoll { chatPoll(name: WAJID.displayNumber) }
}

/// Someone's vote on a poll: which poll, and what they chose now (empty: they took their vote back).
struct WAPollVote: Equatable, Sendable {
    var poll: String
    var choice: [String]
}

/// Every vote Nook received, by poll message id, so a poll shows them again after a restart. No gateway keeps votes
/// (GOWA stores a poll's question and options, never who chose what), and they only reach Nook live; a vote on a poll
/// Nook does not show yet is kept too, for when it does. Kept on disk by `WAPollStore`; nothing else of the message is.
struct WAPollLedger: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// Each voter's choice, by their JID; your own under `WAPoll.me`.
        var votes: [String: [String]] = [:]
        /// Nook saw the poll come in live, so every vote on it since passed through here: its counts are complete.
        var complete = false
        /// The last vote or sighting, for pruning.
        var updated: Date
    }

    /// A poll untouched this long is forgotten, like a chat's read marks.
    static let maxAge = ChatReadMarks.maxAge
    /// At most this many polls are kept, the most recently touched.
    static let limit = 500

    private(set) var polls: [String: Entry] = [:]

    var isEmpty: Bool { polls.isEmpty }

    subscript(poll: String) -> Entry? { polls[poll] }

    /// `voter` chose `choice` on `poll` (empty: took their vote back).
    mutating func record(_ vote: WAPollVote, voter: String, at date: Date = Date()) {
        var entry = polls[vote.poll] ?? Entry(updated: date)
        entry.votes[voter] = vote.choice.isEmpty ? nil : vote.choice
        entry.updated = max(entry.updated, date)
        polls[vote.poll] = entry
    }

    /// The poll `id` came in live: every vote on it from now on is seen.
    mutating func sawLive(_ id: String, at date: Date = Date()) {
        var entry = polls[id] ?? Entry(updated: date)
        entry.complete = true
        entry.updated = max(entry.updated, date)
        polls[id] = entry
    }

    /// `poll` (message `id`) with the votes kept for it; counted when Nook saw it come in live.
    func applied(to poll: WAPoll, id: String) -> WAPoll {
        guard let entry = polls[id] else { return poll }
        var poll = poll
        poll.votes.merge(entry.votes) { _, kept in kept }
        if entry.complete { poll.counted = true }
        return poll
    }

    /// Without polls older than `maxAge`, and the `limit` most recently touched at most.
    func pruned(now: Date = Date()) -> WAPollLedger {
        var ledger = WAPollLedger()
        let recent = polls.filter { now.timeIntervalSince($0.value.updated) < Self.maxAge }
            .sorted { $0.value.updated > $1.value.updated }.prefix(Self.limit)
        ledger.polls = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        return ledger
    }
}

/// Where `WAPollLedger` lives: a small JSON file in Nook's own folder, readable by the user only.
/// Where the ticks of your messages are kept on this Mac (`WAReceiptLedger`): message ids, ticks and who has them, no text.
enum WAReceiptStore {
    static var file: URL { NookPaths.supportDirectory.appendingPathComponent("whatsapp-receipts.json") }

    /// The file of one account (see `WAAccount`): the first account keeps the file it always had.
    static func file(account: String) -> URL {
        account.isEmpty ? file : NookPaths.supportDirectory.appendingPathComponent("whatsapp-receipts-\(account).json")
    }

    static func load(from file: URL = file) -> WAReceiptLedger {
        guard let data = try? Data(contentsOf: file),
              let ledger = try? JSONDecoder().decode(WAReceiptLedger.self, from: data) else { return WAReceiptLedger() }
        return ledger
    }

    /// Writes the ledger; an empty one removes the file.
    static func save(_ ledger: WAReceiptLedger, to file: URL = file) {
        guard !ledger.entries.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum WAPollStore {
    static var file: URL { NookPaths.supportDirectory.appendingPathComponent("whatsapp-poll-votes.json") }

    /// The file of one account (see `WAAccount`): the first account keeps the file it always had.
    static func file(account: String) -> URL {
        account.isEmpty ? file : NookPaths.supportDirectory.appendingPathComponent("whatsapp-poll-votes-\(account).json")
    }

    static func load(from file: URL = file) -> WAPollLedger {
        guard let data = try? Data(contentsOf: file),
              let ledger = try? JSONDecoder().decode(WAPollLedger.self, from: data) else { return WAPollLedger() }
        return ledger.pruned()
    }

    /// Writes the ledger; an empty one removes the file.
    static func save(_ ledger: WAPollLedger, to file: URL = file) {
        let ledger = ledger.pruned()
        guard !ledger.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

// MARK: - Accounts

/// A WhatsApp account linked besides the first one (a business number, a second phone): its own device at GOWA, or its
/// own session at OpenWA, on the same gateway. The first account has no entry: it is the one Nook always linked.
struct WAAccount: Codable, Equatable, Identifiable, Sendable {
    /// The gateway's device id (GOWA) or session name (OpenWA), and what the keys of its chats start with.
    var id: String
    /// What you call it ("Business").
    var name: String

    /// The id of a new account: "nook-" and six random letters and digits, never one already taken.
    static func newID(taken: Set<String>) -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        while true {
            let id = "nook-" + String((0..<6).map { _ in characters.randomElement()! })
            if !taken.contains(id) { return id }
        }
    }

    /// A name as Settings takes it: trimmed, at most 40 characters; empty stays empty (the account then goes by its
    /// number).
    static func cleanName(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
    }
}

/// A WhatsApp chat as the rest of Nook knows it, whichever account it is in: a chat of the first account by its JID
/// alone (so what Nook kept of it from before there were more accounts still holds), one of another account as
/// "<account id>~<JID>". The two never meet: no JID holds a "~".
enum WAChatKey {
    static let separator: Character = "~"

    static func make(_ jid: String, account: String) -> String {
        account.isEmpty ? jid : account + String(separator) + jid
    }

    /// The account and the chat's JID at its gateway.
    static func split(_ key: String) -> (account: String, jid: String) {
        guard let index = key.firstIndex(of: separator) else { return ("", key) }
        return (String(key[..<index]), String(key[key.index(after: index)...]))
    }
}

/// Polls as the gateways describe them. GOWA: `poll: {type: "creation"|"vote", poll_id, question, options: [{name}],
/// selectable_options_count, selected_options}`; OpenWA: `poll: {name, options, allowMultipleAnswers}` on the poll.
enum WAPollData {
    static func gowa(_ value: Any?) -> (poll: WAPoll?, vote: WAPollVote?) {
        guard let p = value as? [String: Any] else { return (nil, nil) }
        let options = (p["options"] as? [Any] ?? []).compactMap { option -> String? in
            ((option as? [String: Any])?["name"] as? String) ?? (option as? String)
        }
        if p["type"] as? String == "vote" {
            guard let id = p["poll_id"] as? String, !id.isEmpty else { return (nil, nil) }
            return (nil, WAPollVote(poll: id, choice: p["selected_options"] as? [String] ?? []))
        }
        guard let question = (p["question"] as? String) ?? (p["name"] as? String) else { return (nil, nil) }
        // 0 is "any number", 1 is one answer.
        let count = (p["selectable_options_count"] as? Int) ?? 1
        return (WAPoll(question: question, options: options, multiple: count != 1), nil)
    }

    static func openwa(_ value: Any?) -> WAPoll? {
        guard let p = value as? [String: Any], let question = p["name"] as? String else { return nil }
        let options = (p["options"] as? [Any] ?? []).compactMap { option -> String? in
            (option as? String) ?? ((option as? [String: Any])?["name"] as? String)
        }
        return WAPoll(question: question, options: options, multiple: p["allowMultipleAnswers"] as? Bool == true)
    }

    /// GOWA's word that a poll was edited or got an option (`type: "edit"|"add_option"`): no new poll, and no message
    /// either. The poll itself shows as it stands the next time its chat opens (see `WAGOWAStoredPolls`).
    static func isChange(_ value: Any?) -> Bool {
        guard let type = (value as? [String: Any])?["type"] as? String else { return false }
        return type == "edit" || type == "add_option"
    }

    /// GOWA's own text of a vote kept in a chat's history ("Poll vote: Sushi", "Poll vote cleared"): it is no message.
    static func isVoteText(_ text: String) -> Bool {
        text.hasPrefix("Poll vote: ") || text == "Poll vote cleared"
    }
}

/// One person's emoji on a message. WhatsApp keeps one per person: a new one replaces theirs, an empty one removes it.
struct WAReaction: Equatable, Sendable {
    var emoji: String
    /// Who reacted (their JID or the network's user id).
    var sender: String
    var fromMe: Bool = false
}

extension Array where Element == WAReaction {
    /// The list after `sender` reacted with `emoji` (empty: their reaction is taken back).
    func applying(_ emoji: String, sender: String, fromMe: Bool) -> [WAReaction] {
        var list = filter { fromMe ? !$0.fromMe : ($0.fromMe || !WAJID.sameReactor($0.sender, sender)) }
        if !emoji.isEmpty { list.append(WAReaction(emoji: emoji, sender: sender, fromMe: fromMe)) }
        return list
    }

    /// The reactions a chat's history shows, with your own as Nook keeps them when the history has none of yours. A
    /// gateway keeps no record of the emoji it sent for Nook itself (GOWA stores only the reactions that came in), so
    /// a history without yours does not mean you took it back: replaced, your emoji would vanish from Nook while
    /// WhatsApp still shows it.
    func keepingMine(from kept: [WAReaction]) -> [WAReaction] {
        guard !contains(where: \.fromMe) else { return self }
        return self + kept.filter(\.fromMe)
    }
}

extension WAMedia {
    /// The file as every app's (`ChatMedia`), from this Mac once the link fetched it (`path`); nil for what is no file
    /// (a location, a contact card, anything else).
    func chatMedia(path: String? = nil) -> ChatMedia? {
        switch self {
        case .image: return ChatMedia(kind: .photo, path: path)
        case .video: return ChatMedia(kind: .video, path: path)
        case .gif: return ChatMedia(kind: .gif, path: path)
        case .audio(let seconds): return ChatMedia(kind: .audio, path: path, seconds: seconds.map(Double.init))
        case .voice(let seconds): return ChatMedia(kind: .voice, path: path, seconds: seconds.map(Double.init))
        case .document(let name): return ChatMedia(kind: .file, name: name, path: path)
        case .sticker: return ChatMedia(kind: .sticker, path: path)
        case .none, .location, .contact, .other: return nil
        }
    }

    /// The gateway's kind of file for one Nook kept as a chat's file (`ChatMedia`): what fetching a file of a message only
    /// Nook's archive still holds needs (`WhatsAppLink.loadPreviews(_:chat:archived:)`).
    init(_ media: ChatMedia) {
        switch media.kind {
        case .photo: self = .image
        case .video: self = .video
        case .gif: self = .gif
        case .sticker: self = .sticker
        case .audio: self = .audio(seconds: media.seconds.map(Int.init))
        case .voice: self = .voice(seconds: media.seconds.map(Int.init))
        case .file: self = .document(name: media.name)
        }
    }

    /// A file Nook can fetch from the gateway and open on this Mac.
    var isOpenable: Bool {
        switch self {
        case .image, .video, .gif, .audio, .voice, .document, .sticker: return true
        case .none, .location, .contact, .other: return false
        }
    }

    /// A safe file name for this file: the document's own name when there is one, else one after its kind, with an
    /// extension the Mac recognizes.
    func safeFileName(given: String?, mimeType: String?) -> String {
        var name: String
        switch self {
        case .document(let own): name = own ?? given ?? "document"
        case .image: name = given ?? "photo"
        case .video: name = given ?? "video"
        case .gif: name = given ?? "gif"
        case .audio, .voice: name = given ?? "voice message"
        case .sticker: name = given ?? "sticker"
        default: name = given ?? "attachment"
        }
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if name.isEmpty { name = "attachment" }
        if (name as NSString).pathExtension.isEmpty, let mimeType,
           let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            name += "." + ext
        }
        return String(name.suffix(120))
    }
}

extension WAMessage {
    /// One line for the pill: the text, else the media's label (English keys, localized by the view).
    var previewKey: (key: String, value: String) {
        switch media {
        case .none: return ("", text)
        case .image: return ("whatsapp.media.photo", text)
        case .video: return ("whatsapp.media.video", text)
        case .gif: return ("chat.media.gif", text)
        case .audio(let s), .voice(let s): return ("whatsapp.media.voice", s.map(WAJID.duration) ?? "")
        case .document(let name): return ("whatsapp.media.document", name ?? text)
        case .sticker: return ("whatsapp.media.sticker", "")
        case .location: return ("whatsapp.media.location", "")
        case .contact: return ("whatsapp.media.contact", "")
        case .other: return ("whatsapp.media.other", text)
        }
    }
}

struct WAConversation: Identifiable, Equatable, Sendable {
    var id: String   // the chat JID
    var name: String
    var isGroup: Bool
    var kind: WAJID.Kind { WAJID.kind(id) }
    /// Newest last, the last `capacity` only.
    var messages: [WAMessage] = []
    /// How many messages are kept: `WAInbox.keep` until "Load older messages" raises it for this chat.
    var capacity = WAInbox.keep
    /// False once the gateway has no older messages than the ones kept.
    var hasOlder = true
    /// Whether the chat can load older messages: the gateway may have more. Not tied to how many are kept: a message
    /// that shows nothing (a blank, a vote) leaves the chat short of its capacity without being its start.
    var canLoadOlder: Bool { hasOlder && !messages.isEmpty }
    var unread: Int = 0
    var lastActivity: Date
    /// A group's other members (you left out), once the gateway was asked; nil while that is not known.
    var members: [WAMember]? = nil
    /// What the gateway says about the group besides its people, once asked (`WAInbox.setMembers`).
    var profile: WAGroupProfile? = nil
    /// What the gateway says about the person of a private chat (their "about" line, business details), once asked.
    var person: ChatProfile? = nil
    /// The newest emoji someone else put on one of your messages here (`person`: their id): the chat's line while
    /// nothing newer was written.
    var reaction: ChatReactionNote? = nil

    /// The emoji the chat's line shows instead of its newest message: one that came after it, on a message still here.
    var newestReaction: ChatReactionNote? {
        guard let reaction, reaction.date >= (messages.last?.date ?? .distantPast),
              messages.contains(where: { $0.id == reaction.message }) else { return nil }
        return reaction
    }

    /// A member's name in this group: the one the gateway gives, else the name they wrote under here, else their number.
    func memberName(_ id: String) -> String {
        var index = WAMemberIndex(self)
        return index.name(id)
    }

    /// The other members by name, as the group's info lists them.
    var memberNames: [String] {
        var index = WAMemberIndex(self)
        return index.all
    }
}

/// Who is who in a group, made once from its members and messages. Matching an id compares it with every id of every
/// member and every sender, digit by digit; naming each member of a big group that way, for each of your messages and
/// on every redraw, took most of the main thread. Here each id is looked up by its keys instead: the same answers as
/// `WAMember.matches(_:)` and `WAJID.sameReactor(_:_:)`, in one pass over the group.
struct WAMemberIndex {
    private let members: [WAMember]
    /// The first member each key belongs to: "d" + the digits of an id, "e" + the id itself, "n" + it normalized.
    private var memberByKey: [String: Int] = [:]
    /// The newest message someone else wrote under a name, per key ("d" + digits, "e" + the id): its place and the name.
    private var writtenByKey: [String: (place: Int, name: String)] = [:]
    private var named: [String: String] = [:]
    /// The name behind each tag's digits, nil where none is known.
    private var mentioned: [String: String?] = [:]
    private var listed: [String]?
    /// Your Contacts and the phone's: a saved contact shows by the name you gave it, as in WhatsApp.
    private let book: WANameBook

    init(_ conversation: WAConversation, book: WANameBook = WANameBook()) {
        self.book = book
        members = conversation.members ?? []
        for (index, member) in members.enumerated() {
            for id in member.ids {
                for key in Self.memberKeys(id) where memberByKey[key] == nil { memberByKey[key] = index }
            }
        }
        for (place, message) in conversation.messages.enumerated() where !message.fromMe && !message.senderName.isEmpty {
            for key in Self.writerKeys(message.sender) { writtenByKey[key] = (place, message.senderName) }
        }
    }

    /// `WAMember.matches(_:)` holds when the digits agree (and are not empty), the ids are equal, or their normalized forms are.
    private static func memberKeys(_ id: String) -> [String] {
        let digits = WAJID.digits(id)
        return (digits.isEmpty ? [] : ["d" + digits]) + ["e" + id, "n" + WAJID.normalized(id)]
    }

    /// `WAJID.sameReactor(_:_:)` holds when the digits agree (and are not empty) or the ids are equal.
    private static func writerKeys(_ id: String) -> [String] {
        let digits = WAJID.digits(id)
        return (digits.isEmpty ? [] : ["d" + digits]) + ["e" + id]
    }

    /// A member's name: a saved contact's (`WANameBook`), else the one the gateway gives, else the name they wrote under
    /// here, else their number.
    mutating func name(_ id: String) -> String {
        if let known = named[id] { return known }
        let found = lookUp(id)
        named[id] = found
        return found
    }

    private func lookUp(_ id: String) -> String {
        known(id) ?? WAJID.displayNumber(id)
    }

    /// A member's name when anyone knows it; nil where only their number is known.
    private func known(_ id: String) -> String? {
        if let first = Self.memberKeys(id).compactMap({ memberByKey[$0] }).min() {
            // Any of the member's ids may be the one a contact is saved under (their number when this is their @lid).
            if let saved = book.name(any: members[first].ids) { return saved }
            if !members[first].name.isEmpty { return members[first].name }
        }
        if let saved = book.name(id) { return saved }
        if let written = Self.writerKeys(id).compactMap({ writtenByKey[$0] }).max(by: { $0.place < $1.place }) {
            return written.name
        }
        return nil
    }

    /// The text with every tag by name, as WhatsApp shows it (`ChatMentions`): "@31612345678" (a number, or an @lid's
    /// digits) becomes "@Anna" when the group or your Contacts know who that is, and stays as it is otherwise.
    mutating func namingMentions(in text: String) -> String {
        ChatMentions.named(text) { mentionName($0) }
    }

    private mutating func mentionName(_ digits: String) -> String? {
        if let cached = mentioned[digits] { return cached }
        let found = known(digits + "@s.whatsapp.net") ?? known(digits + "@lid")
        mentioned[digits] = found
        return found
    }

    /// The other members by name, as the group's info lists them.
    var all: [String] {
        mutating get {
            if let listed { return listed }
            let made = members.map { member in
                book.name(any: member.ids) ?? (member.name.isEmpty ? name(member.ids.first ?? "") : member.name)
            }
            listed = made
            return made
        }
    }
}

/// One member of a group: every id the gateway knows them by (their number, their @lid, a network's user id) and
/// their name, when it gives one.
struct WAMember: Equatable, Sendable {
    var ids: [String]
    var name: String
    /// An admin of the group (its owner too), when the gateway says.
    var admin = false

    func matches(_ id: String) -> Bool {
        ids.contains { WAJID.sameReactor($0, id) || WAJID.normalized($0) == WAJID.normalized(id) }
    }
}

/// What the gateway says about a group besides its people, by JIDs as it gives them: the description, who set it and
/// when, when the group was made and by whom, and who may write and edit. Named once the chat is shown
/// (`WhatsAppExport.profile`).
struct WAGroupProfile: Equatable, Sendable {
    var about: String? = nil
    var aboutBy: String? = nil
    var aboutSince: Date? = nil
    var created: Date? = nil
    var createdBy: String? = nil
    var adminsOnly: Bool? = nil
    var locked: Bool? = nil
    /// You are one of its admins.
    var youAreAdmin = false
}

/// A group as the gateway describes it: its people and the rest (`WAGroupProfile`).
struct WAGroupInfo: Equatable, Sendable {
    var members: [WAMember]
    var profile: WAGroupProfile? = nil
}

/// What one chat does when a message arrives: the shared per-chat choice (`ChatMode`), by its old WhatsApp name.
typealias WAChatMode = ChatMode

/// What one WhatsApp account sorts its gateway's messages by: the notice rules every chat app follows
/// (`ChatNoticeRules`), keyed by this account's normalized JIDs (`ChatNoticeRulesStore.filters(account:)` makes them
/// from the shared ones), plus the chats muted on the phone. Every decision goes through the shared rules, so WhatsApp's
/// own list and the shared inbox never disagree.
struct WAFilters: Equatable, Sendable {
    /// The shared rules, by normalized JID under the app "whatsapp".
    var rules = ChatNoticeRules()
    /// Chats muted on the phone (normalized JIDs), as the gateway says (`WhatsAppLink.mutedChats`): quiet while their
    /// choice in Nook is automatic, as every app's chat muted in the app (`InboxThread.mutedInApp`).
    var mutedInApp: Set<String> = []

    private static let app = "whatsapp"

    /// Groups stay quiet unless the message mentions you.
    var muteGroups: Bool {
        get { rules.quietKinds(for: Self.app).contains(.group) }
        set { rules.setQuiet(newValue, kind: .group, app: Self.app) }
    }
    /// Status updates (status@broadcast) stay quiet.
    var muteStatus: Bool {
        get { rules.quietKinds(for: Self.app).contains(.status) }
        set { rules.setQuiet(newValue, kind: .status, app: Self.app) }
    }
    /// Channels (…@newsletter) stay quiet.
    var muteChannels: Bool {
        get { rules.quietKinds(for: Self.app).contains(.channel) }
        set { rules.setQuiet(newValue, kind: .channel, app: Self.app) }
    }
    /// Chats never shown (normalized JIDs).
    var ignored: Set<String> {
        get { rules.hidden }
        set { rules.hidden = newValue }
    }
    /// Per chat (normalized JID): louder or quieter than its kind. Absent means automatic.
    var modes: [String: WAChatMode] {
        get { rules.modes }
        set { rules.modes = newValue }
    }

    func mode(for chat: String) -> WAChatMode { rules.mode(for: WAJID.normalized(chat)) }

    mutating func setMode(_ mode: WAChatMode, for chat: String) { rules.setMode(mode, for: WAJID.normalized(chat)) }

    private static func kind(_ chat: String) -> ChatKind { ChatKind(WAJID.kind(chat)) }

    /// Whether a chat's kind keeps it quiet, before any per-chat choice.
    func kindIsQuiet(_ chat: String) -> Bool { rules.kindIsQuiet(Self.kind(chat), app: Self.app) }

    /// Whether a message in this chat stays silent (`ChatNoticeRules.isQuiet`): the per-chat choice first, then the
    /// phone's mute and the kind's rule. A mention in an automatic group still reaches you; a muted chat never does.
    func isQuiet(_ chat: String, mentionsMe: Bool = false) -> Bool {
        let key = WAJID.normalized(chat)
        return rules.isQuiet(chat: key, app: Self.app, kind: Self.kind(key), mentionsMe: mentionsMe,
                             mutedInApp: mutedInApp.contains(key))
    }

    /// Whether the chat shows in the account's list and counts (`ChatNoticeRules.isVisible`).
    func isVisible(_ conversation: WAConversation) -> Bool {
        let key = WAJID.normalized(conversation.id)
        return rules.isVisible(chat: key, app: Self.app, kind: Self.kind(key), mutedInApp: mutedInApp.contains(key),
                               incoming: conversation.messages.lazy.filter { !$0.fromMe }.map(\.mentionsMe))
    }
}

extension ChatKind {
    /// WhatsApp's kind of chat by its JID, by the shared name.
    init(_ kind: WAJID.Kind) {
        switch kind {
        case .person: self = .person
        case .group: self = .group
        case .status: self = .status
        case .channel: self = .channel
        }
    }
}

enum WAJID {
    /// The kinds of chat WhatsApp has, told apart by the JID's server.
    enum Kind: String, Sendable { case person, group, status, channel }

    static func isGroup(_ jid: String) -> Bool { jid.hasSuffix("@g.us") }
    /// The status updates of your contacts arrive as one chat, status@broadcast.
    static func isStatus(_ jid: String) -> Bool { jid.lowercased().hasPrefix("status@") }
    /// A channel (a one-way broadcast you follow).
    static func isChannel(_ jid: String) -> Bool { jid.hasSuffix("@newsletter") }

    static func kind(_ jid: String) -> Kind {
        if isGroup(jid) { return .group }
        if isStatus(jid) { return .status }
        if isChannel(jid) { return .channel }
        return .person
    }

    /// "33612345678@s.whatsapp.net" → "+33 6 12 34 56 78"-ish: the digits with a plus.
    static func displayNumber(_ jid: String) -> String {
        let user = jid.split(separator: "@").first.map(String.init) ?? jid
        let digits = user.split(separator: ":").first.map(String.init) ?? user
        return digits.allSatisfy(\.isNumber) && !digits.isEmpty ? "+" + digits : digits
    }

    /// Whether a group's name is only a stand-in for its id: empty, the id itself, what a gateway makes of it
    /// ("Group 31622360496-1542111077"), or only numbers without a letter (the members' phone numbers in a row).
    /// Such a group is asked for its real name.
    static func isPlaceholderName(_ name: String, for jid: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let user = jid.split(separator: "@").first.map(String.init) ?? jid
        let onlyNumbers = !trimmed.contains { $0.isLetter } && trimmed.filter(\.isNumber).count >= 7
        return trimmed.isEmpty || trimmed == jid || trimmed == displayNumber(jid) || (!user.isEmpty && trimmed.contains(user))
            || onlyNumbers
    }

    /// A group's name as handed to the shared inbox: one only known by its id ("Group 1203…", until the gateway names it)
    /// keeps the real name the inbox already `shown`, from before a relaunch or an earlier read, instead of losing it.
    static func keepingGroupName(_ name: String, for jid: String, shown: String?) -> String {
        guard isGroup(jid), isPlaceholderName(name, for: jid), let shown, !isPlaceholderName(shown, for: jid) else { return name }
        return shown
    }

    /// Two letters for the avatar: "Marie Dupont" → "MD", "+33 6…" → "#".
    static func initials(_ name: String) -> String {
        let words = name.split { $0 == " " || $0 == "-" }.filter { $0.first?.isLetter == true }
        let letters = words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }
        return letters.isEmpty ? "#" : letters.joined()
    }

    /// 12 → "0:12", 75 → "1:15".
    static func duration(_ seconds: Int) -> String {
        String(format: "%d:%02d", max(0, seconds) / 60, max(0, seconds) % 60)
    }

    /// The same person under its several forms: "33612345678:12@s.whatsapp.net" and
    /// "33612345678@c.us" are one chat.
    static func normalized(_ jid: String) -> String {
        let parts = jid.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return jid }
        let user = parts[0].split(separator: ":").first.map(String.init) ?? parts[0]
        let server = parts[1] == "c.us" ? "s.whatsapp.net" : parts[1]
        return "\(user)@\(server)"
    }

    /// The link that opens a person's chat in the WhatsApp Mac app: "whatsapp://send?phone=33612345678". Nil for a
    /// group, a channel or an id that is no phone number, which have no such link.
    static func appLink(_ jid: String) -> URL? {
        let parts = normalized(jid).split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[1] == "s.whatsapp.net", !parts[0].isEmpty, parts[0].allSatisfy(\.isASCII),
              parts[0].allSatisfy(\.isNumber) else { return nil }
        return URL(string: "whatsapp://send?phone=" + parts[0])
    }
}

/// A chat's unread messages as Nook counted them when it last ran. The inbox lives in memory and the history loaded at
/// the next launch counts nothing as new, and GOWA keeps no unread count of its own: without this, every chat came back
/// read after a restart.
struct WAUnreadCarry: Codable, Equatable, Sendable {
    var count: Int
    /// The newest message counted: reading the chat (in Nook, in WhatsApp) or answering in it after this ends the carry.
    var last: Date

    /// Still unread: nothing read the chat or answered in it since its newest counted message.
    func holds(readSince: Date?) -> Bool {
        count > 0 && (readSince.map { $0 < last } ?? true)
    }

    /// What the next launch starts from, by chat: the carries that still hold plus what came in since. `readSince` says
    /// when a chat was last read or answered in; carries older than `ChatReadMarks.maxAge` are forgotten.
    static func kept(carried: [String: WAUnreadCarry], inbox: WAInbox, readSince: (String) -> Date?,
                     now: Date = Date()) -> [String: WAUnreadCarry] {
        var kept = carried.filter { key, carry in
            carry.holds(readSince: readSince(key)) && now.timeIntervalSince(carry.last) < ChatReadMarks.maxAge
        }
        for conversation in inbox.conversations.values where conversation.unread > 0 {
            let newest = conversation.messages.last { !$0.fromMe }?.date ?? conversation.lastActivity
            let earlier = kept[conversation.id]
            kept[conversation.id] = WAUnreadCarry(count: conversation.unread + (earlier?.count ?? 0),
                                                  last: max(newest, earlier?.last ?? .distantPast))
        }
        return kept
    }
}

/// The conversations, grouped by chat: one entry per conversation, never one per message.
struct WAInbox: Equatable, Sendable {
    /// Messages kept per chat (in memory only): enough for the notch card to scroll back a while.
    static let keep = 50
    /// Messages "Load older messages" adds to what a chat keeps.
    static let olderStep = 50
    /// An opened chat fetches its messages from the gateway again once the last fetch is this old.
    static let historyRefresh: TimeInterval = 30

    /// Whether a chat last fetched at `last` (nil: never) is fetched again on open. Not only once: what came in while
    /// the live feed was down (yesterday's chat, open again today) would otherwise never show. A clock set back
    /// since then counts as due too.
    static func historyDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last)
        return elapsed < 0 || elapsed >= historyRefresh
    }

    /// A chat's newest `limit` messages from the gateway's history and what Nook kept, each once (the kept copy wins:
    /// it has the ticks and reactions that came in since), oldest first.
    static func newest(_ fetched: [WAMessage], _ kept: [WAMessage], limit: Int) -> [WAMessage] {
        var byId: [String: WAMessage] = [:]
        for message in fetched { byId[message.id] = message }
        for message in kept { byId[message.id] = message }
        return Array(byId.values.sorted { $0.date < $1.date }.suffix(limit))
    }

    /// How far back the chat list is looked through for chats whose newest message never came in.
    static let catchUpWindow: TimeInterval = 2 * 86_400
    /// The most chats fetched in one pass of the chat list.
    static let catchUpLimit = 10

    /// The chats the gateway's list says moved later than the newest message Nook holds of them (by more than a second,
    /// the rounding of the two): that message never came in live (a webhook or poll that missed it), and the row would
    /// sit under "Today" with Friday's line and time. A chat Nook holds nothing of yet counts only when it moved after
    /// `liveSince` (the moment the link began listening): its message should have come in live, and a quiet group you
    /// wrote in from the phone would otherwise stay without it until someone else writes there. An older row without a
    /// line gets it from `loadLine`. Moved within `catchUpWindow`, and not asked for that same move before (`asked`): a
    /// newest message that shows nothing (a vote, a blank) is never asked for again and again. Newest first,
    /// `catchUpLimit` at most.
    func behind(_ chats: [WAChatInfo], asked: [String: Date], liveSince: Date? = nil, now: Date = Date()) -> [WAChatInfo] {
        let since = now.addingTimeInterval(-Self.catchUpWindow)
        return chats.filter { chat in
            guard chat.last > since, asked[chat.jid] != chat.last, WAJID.kind(chat.jid) != .status else { return false }
            guard let newest = conversations[chat.jid]?.messages.last?.date else {
                return liveSince.map { chat.last > $0 } ?? false
            }
            return newest < chat.last.addingTimeInterval(-1)
        }
        .sorted { $0.last > $1.last }
        .prefix(Self.catchUpLimit)
        .map { $0 }
    }

    private(set) var conversations: [String: WAConversation] = [:]
    /// Every vote received, kept across restarts (see `WAPollLedger`).
    private(set) var pollLedger: WAPollLedger
    /// The ticks of your messages as they came in, kept across restarts (see `WAReceiptLedger`): the gateways' history
    /// has none, so an older message gets its real ticks from here.
    private(set) var receiptLedger: WAReceiptLedger
    /// Your Contacts and the phone's: a private chat with a saved contact is called by the name you gave them.
    private(set) var names = WANameBook()
    private var seenIds: Set<String> = []
    /// The same ids in arrival order, so the oldest are the ones forgotten.
    private var seenOrder: [String] = []
    /// Receipts that came before their message (the gateway's webhook can beat the answer to the send itself).
    private var earlyReceipts: [String: WAReceipt] = [:]
    /// Messages deleted for everyone from Nook: a chat's history from the gateway may still list one for a while, and it
    /// never comes back (a few hundred at most).
    private var deletedIds: Set<String> = []

    /// Newest activity first.
    var sorted: [WAConversation] {
        conversations.values.sorted { $0.lastActivity > $1.lastActivity }
    }

    var totalUnread: Int { conversations.values.reduce(0) { $0 + $1.unread } }

    init(polls: WAPollLedger = WAPollLedger(), receipts: WAReceiptLedger = WAReceiptLedger()) {
        pollLedger = polls
        receiptLedger = receipts
    }

    enum Outcome: Equatable { case duplicate, ignored, quiet, notify }

    /// Adds a message to its conversation. `.notify` when it should reach you (Mochi reacts),
    /// `.quiet` when it is kept but stays silent (a muted group, your own message).
    /// `history`: an older message loaded on demand (a conversation opened): kept, never counted
    /// as unread, never announced.
    /// `quietBefore`: someone else's message written before this moment is a catch-up (the Mac slept, the gateway was
    /// down), likely read on the phone meanwhile: kept like history, never counted as unread, never announced.
    @discardableResult
    mutating func add(_ message: WAMessage, filters: WAFilters, name: String? = nil, history: Bool = false,
                      quietBefore: Date? = nil) -> Outcome {
        let chat = WAJID.normalized(message.chat)
        let seen = seenIds.contains(message.id)
        // An older message the chat let go of (it kept fewer then) comes back when its history is loaded.
        let letGo = seen && history && message.pollVote == nil
            && conversations[chat]?.messages.contains(where: { $0.id == message.id }) != true
        guard !deletedIds.contains(message.id) else { return .ignored }
        guard !seen || letGo else {
            refresh(message, in: chat)
            return .duplicate
        }
        guard !filters.ignored.contains(chat) else { return .ignored }
        // A blank is dropped before its id counts as seen: WhatsApp can deliver a group message twice under one id, first
        // as a blank (it only hands over the sender's key, which the gateway passes on as a message) and then with its
        // text. Seen, the real one was a duplicate, never new, and came in only later with the history, read.
        guard !message.isBlank else { return .ignored }
        if !seen {
            seenIds.insert(message.id)
            seenOrder.append(message.id)
            if seenOrder.count > 2_000 {
                let dropped = seenOrder.prefix(1_000)
                seenOrder.removeFirst(1_000)
                for id in dropped { seenIds.remove(id) }
            }
        }
        // A vote is no message of its own: it moves the counts of the poll it is on.
        if let vote = message.pollVote {
            applyVote(vote, chat: chat, voter: message.fromMe ? WAPoll.me : message.sender)
            return .quiet
        }

        let kind = WAJID.kind(chat)
        let isGroup = kind == .group
        let number = kind == .status ? tr("whatsapp.kind.status") : WAJID.displayNumber(chat)
        // In a private chat the other person names it: never your own name on your own message.
        let personName = kind != .person || message.fromMe ? nil : nonEmpty(message.senderName)
        var conversation = conversations[chat] ?? WAConversation(
            id: chat, name: name ?? message.chatName ?? personName ?? number,
            isGroup: isGroup, lastActivity: message.date)
        // A stand-in for the id ("Group 3162…", the id itself) never replaces a real name the chat already has.
        if kind == .person, let saved = names.name(chat) {
            conversation.name = saved
        } else if let name = name ?? message.chatName, !name.isEmpty,
           !WAJID.isPlaceholderName(name, for: chat) || WAJID.isPlaceholderName(conversation.name, for: chat) {
            conversation.name = name
        } else if conversation.name == number, let personName { conversation.name = personName }
        var msg = message
        msg.chat = chat
        if var poll = msg.poll {
            // A poll seen live has every vote from here on; one from history or a catch-up may have had votes before.
            if history || quietBefore.map({ message.date < $0 }) == true {
                poll.counted = false
            } else {
                pollLedger.sawLive(msg.id)
            }
            msg.poll = pollLedger.applied(to: poll, id: msg.id)
        }
        if msg.fromMe {
            // What came in for it before, also before a restart: the history it comes from says nothing of its ticks.
            msg = receiptLedger.restored(msg)
            if isGroup, !msg.readers.isEmpty {
                msg.receipt = ChatReceipts.overall(Array(msg.readers.values), members: conversation.members?.count,
                                                   current: msg.receipt ?? .sent)
            }
            // Your own message that just went out has reached WhatsApp's server: one tick.
            if msg.receipt == nil, !history { msg.receipt = .sent }
            if let early = earlyReceipts.removeValue(forKey: msg.id) { msg.receipt = (msg.receipt ?? .sent).advanced(to: early) }
        }
        conversation.messages.append(msg)
        conversation.messages.sort { $0.date < $1.date }
        if conversation.messages.count > conversation.capacity {
            conversation.messages.removeFirst(conversation.messages.count - conversation.capacity)
        }
        conversation.lastActivity = max(conversation.lastActivity, message.date)

        let outcome: Outcome
        if history || message.deleted || message.membership != nil || message.groupChange != nil
            || (!message.fromMe && quietBefore.map { message.date < $0 } == true) {
            // A change in who is in a group is no news, as in WhatsApp itself.
            outcome = .quiet
        } else if message.fromMe {
            // You answered from the phone: it is read there.
            conversation.unread = 0
            outcome = .quiet
        } else {
            conversation.unread += 1
            outcome = filters.isQuiet(chat, mentionsMe: message.mentionsMe) ? .quiet : .notify
        }
        conversations[chat] = conversation
        return outcome
    }

    /// A delivery or read receipt for your own messages: their ticks move forward, never back. In a private chat the
    /// other person also keeps when it reached them and when they read it, for the message's info. The chat whose ticks
    /// changed, nil when none did (a receipt for an incoming message, or for one Nook doesn't keep).
    @discardableResult
    mutating func applyReceipt(_ status: WAReceipt, ids: [String], chat: String, at date: Date = Date()) -> String? {
        let key = WAJID.normalized(chat)
        // The gateway can name a person's chat differently (their @lid against their number), and Nook can keep both: the
        // named chat first, then every other one for what it does not hold. A group's id is always the same.
        let others = WAJID.kind(key) == .group && conversations[key] != nil ? [] : conversations.keys.filter { $0 != key }
        let keys = (conversations[key] != nil ? [key] : []) + others
        let named = Set(ids)
        var pending = named
        var changed: String?
        for chatKey in keys {
            guard var conversation = conversations[chatKey] else { continue }
            var touched = false
            for index in conversation.messages.indices where pending.contains(conversation.messages[index].id) {
                pending.remove(conversation.messages[index].id)
                guard conversation.messages[index].fromMe else { continue }
                let old = conversation.messages[index].receipt
                let new = (old ?? .sent).advanced(to: status)
                if new != old { conversation.messages[index].receipt = new; touched = true }
                if WAJID.kind(chatKey) == .person, status >= .delivered {
                    let reader = conversation.messages[index].readers[chatKey] ?? ChatReader(name: chatKey, receipt: .sent)
                    let next = reader.advanced(to: status, at: date)
                    if next != reader { conversation.messages[index].readers[chatKey] = next; touched = true }
                }
                receiptLedger.record(conversation.messages[index])
            }
            // In a private chat, reading a message reads everything you sent before it, as WhatsApp itself shows: a
            // receipt often names only the newest of them, and the earlier ones would wait at two grey ticks.
            if WAJID.kind(chatKey) == .person, status >= .read,
               let newest = conversation.messages.lazy.filter({ $0.fromMe && named.contains($0.id) }).map(\.date).max() {
                for index in conversation.messages.indices where conversation.messages[index].fromMe
                    && conversation.messages[index].date < newest && !named.contains(conversation.messages[index].id) {
                    let old = conversation.messages[index].receipt ?? .sent
                    guard old >= .sent, old < status else { continue }
                    conversation.messages[index].receipt = old.advanced(to: status)
                    let reader = conversation.messages[index].readers[chatKey] ?? ChatReader(name: chatKey, receipt: .sent)
                    conversation.messages[index].readers[chatKey] = reader.advanced(to: status, at: date)
                    receiptLedger.record(conversation.messages[index])
                    touched = true
                }
            }
            if touched { conversations[chatKey] = conversation; changed = chatKey }
            if pending.isEmpty { break }
        }
        // Not here yet: kept a little while for the message itself (only ids never seen; a few hundred at most).
        for id in pending where !seenIds.contains(id) {
            earlyReceipts[id] = (earlyReceipts[id] ?? status).advanced(to: status)
        }
        // An older message the chat no longer keeps: its ticks wait in the ledger for when its history comes back.
        for id in pending where seenIds.contains(id) {
            receiptLedger.note(id, receipt: status, reader: nil, at: date)
            // A receipt that names no chat (OpenWA's may not) has no person to keep it for.
            if !key.isEmpty, WAJID.kind(key) == .person { receiptLedger.note(id, receipt: status, reader: key, at: date) }
        }
        if earlyReceipts.count > 500 { earlyReceipts.removeAll() }
        return changed
    }

    /// Lets a chat keep `WAInbox.olderStep` more messages; the new capacity, nil when Nook has no such chat.
    mutating func growCapacity(_ chat: String) -> Int? {
        let key = WAJID.normalized(chat)
        guard var conversation = conversations[key] else { return nil }
        conversation.capacity = max(conversation.capacity, conversation.messages.count) + Self.olderStep
        conversations[key] = conversation
        return conversation.capacity
    }

    /// Records that the gateway had no more than `capacity` messages of this chat: nothing older to load.
    mutating func markOldestReached(_ chat: String) {
        let key = WAJID.normalized(chat)
        guard var conversation = conversations[key], conversation.hasOlder else { return }
        conversation.hasOlder = false
        conversations[key] = conversation
    }

    /// A message Nook already keeps, as the gateway shows it again (a chat's history): its reactions as they stand now,
    /// your message's ticks when the history says more (a receipt that came while the webhook was down), and what it
    /// answers when that was not known yet.
    private mutating func refresh(_ message: WAMessage, in chat: String) {
        guard var conversation = conversations[chat],
              let index = conversation.messages.firstIndex(where: { $0.id == message.id }) else { return }
        var kept = conversation.messages[index]
        guard !kept.deleted else { return }
        // Deleted or edited since it was kept: a history that says so shows it.
        if message.deleted {
            conversation.messages[index] = kept.withdrawn()
            conversations[chat] = conversation
            return
        }
        if message.edited, !message.text.isEmpty {
            kept.text = message.text
            kept.edited = true
        }
        if !message.reactions.isEmpty { kept.reactions = message.reactions.keepingMine(from: kept.reactions) }
        if kept.fromMe, let receipt = message.receipt {
            kept.receipt = kept.receipt.map { $0.advanced(to: receipt) } ?? receipt
            receiptLedger.record(kept)
        }
        if kept.replyTo == nil { kept.replyTo = message.replyTo }
        if kept.quotedText == nil { kept.quotedText = message.quotedText }
        if kept.poll == nil, var poll = message.poll {
            poll.counted = false
            kept.poll = pollLedger.applied(to: poll, id: message.id)
        }
        guard kept != conversation.messages[index] else { return }
        conversation.messages[index] = kept
        conversations[chat] = conversation
    }

    /// One group member's receipt for your own messages: that member moves forward in the message's info, and once every
    /// member has it (or read it) the message's own ticks follow, as WhatsApp's do. The chat that changed, nil when none
    /// did (their own message, one Nook doesn't keep, or a receipt that says nothing new).
    @discardableResult
    mutating func applyMemberReceipt(_ status: WAReceipt, ids: [String], chat: String, member: String,
                                     at date: Date = Date()) -> String? {
        let key = WAJID.normalized(chat)
        guard !member.isEmpty, status >= .delivered else { return nil }
        let wanted = Set(ids)
        // A message the chat no longer keeps: who has it waits in the ledger for when its history comes back.
        let kept = Set(conversations[key]?.messages.map(\.id) ?? [])
        for id in wanted where !kept.contains(id) {
            let slot = receiptLedger.entries[id]?.readers.keys.first { WAJID.sameReactor($0, member) } ?? member
            receiptLedger.note(id, receipt: status, reader: slot, at: date)
        }
        guard var conversation = conversations[key] else { return nil }
        var touched = false
        for index in conversation.messages.indices where wanted.contains(conversation.messages[index].id) {
            guard conversation.messages[index].fromMe else { continue }
            var message = conversation.messages[index]
            let slot = message.readers.keys.first { WAJID.sameReactor($0, member) } ?? member
            let reader = message.readers[slot] ?? ChatReader(name: slot, receipt: .sent)
            message.readers[slot] = reader.advanced(to: status, at: date)
            message.receipt = ChatReceipts.overall(Array(message.readers.values), members: conversation.members?.count,
                                                   current: message.receipt ?? .sent)
            if message != conversation.messages[index] { conversation.messages[index] = message; touched = true }
            receiptLedger.record(message)
        }
        guard touched else { return nil }
        conversations[key] = conversation
        return key
    }

    /// A group's members as the gateway lists them (you left out): its info lists them, and the ticks of your messages
    /// that every member already has catch up. False when nothing changed.
    @discardableResult
    /// What the gateway says about the person of a private chat. True when the conversation changed.
    mutating func setPerson(_ person: ChatProfile, chat: String) -> Bool {
        let key = WAJID.normalized(chat)
        guard var conversation = conversations[key], conversation.person != person else { return false }
        conversation.person = person
        conversations[key] = conversation
        return true
    }

    mutating func setMembers(_ members: [WAMember], profile: WAGroupProfile? = nil, chat: String) -> Bool {
        let key = WAJID.normalized(chat)
        guard var conversation = conversations[key],
              conversation.members != members || (profile != nil && conversation.profile != profile) else { return false }
        conversation.members = members
        if let profile { conversation.profile = profile }
        for index in conversation.messages.indices where conversation.messages[index].fromMe && !conversation.messages[index].readers.isEmpty {
            let message = conversation.messages[index]
            conversation.messages[index].receipt = ChatReceipts.overall(Array(message.readers.values), members: members.count,
                                                                        current: message.receipt ?? .sent)
        }
        conversations[key] = conversation
        return true
    }

    /// Someone voted on a poll (an empty choice takes their vote back): kept in `pollLedger`, also for a poll Nook does
    /// not show yet. The chat that changed, nil when Nook does not keep that poll.
    @discardableResult
    mutating func applyVote(_ vote: WAPollVote, chat: String, voter: String) -> String? {
        pollLedger.record(vote, voter: voter)
        let key = WAJID.normalized(chat)
        let keys = conversations[key] != nil ? [key] : Array(conversations.keys)
        for chatKey in keys {
            guard var conversation = conversations[chatKey],
                  let index = conversation.messages.firstIndex(where: { $0.id == vote.poll && $0.poll != nil }) else { continue }
            conversation.messages[index].poll?.votes[voter] = vote.choice.isEmpty ? nil : vote.choice
            conversations[chatKey] = conversation
            return chatKey
        }
        return nil
    }

    /// Someone put `emoji` on a message (an empty one takes theirs back). The chat that changed, nil when Nook does not
    /// keep that message.
    @discardableResult
    mutating func applyReaction(_ emoji: String, message id: String, chat: String, sender: String, fromMe: Bool,
                                 now: Date = Date()) -> String? {
        let key = WAJID.normalized(chat)
        // As with receipts, the gateway can name the chat differently: then every chat is looked at.
        let keys = conversations[key] != nil ? [key] : Array(conversations.keys)
        for chatKey in keys {
            guard var conversation = conversations[chatKey],
                  let index = conversation.messages.firstIndex(where: { $0.id == id }) else { continue }
            conversation.messages[index].reactions = conversation.messages[index].reactions
                .applying(emoji, sender: sender, fromMe: fromMe)
            let target = conversation.messages[index]
            if !fromMe, !emoji.isEmpty, target.fromMe {
                conversation.reaction = ChatReactionNote(emoji: emoji, person: sender, message: id, text: target.text, date: now)
            } else if !fromMe, emoji.isEmpty, conversation.reaction?.message == id,
                      conversation.reaction.map({ WAJID.sameReactor($0.person, sender) }) == true {
                // The emoji the line shows was taken back.
                conversation.reaction = nil
            }
            conversations[chatKey] = conversation
            return chatKey
        }
        return nil
    }

    /// A message's new text: yours once the gateway took the edit, or anyone's edited on their phone. It says "Edited"
    /// from then on. The chat that changed, nil when Nook does not keep that message.
    @discardableResult
    mutating func applyEdit(_ text: String, message id: String, chat: String) -> String? {
        let key = WAJID.normalized(chat)
        let keys = conversations[key] != nil ? [key] : Array(conversations.keys)
        for chatKey in keys {
            guard var conversation = conversations[chatKey],
                  let index = conversation.messages.firstIndex(where: { $0.id == id }) else { continue }
            guard !conversation.messages[index].deleted, conversation.messages[index].text != text else { return nil }
            conversation.messages[index].text = text
            conversation.messages[index].edited = true
            conversations[chatKey] = conversation
            return chatKey
        }
        return nil
    }

    /// A message deleted for everyone (by you from Nook, or by whoever wrote it): it stays in the chat as deleted, as on
    /// the phone, and a later history does not bring back what it said. The chat that changed, nil when Nook did not keep
    /// that message.
    @discardableResult
    mutating func applyDelete(message id: String, chat: String) -> String? {
        deletedIds.insert(id)
        if deletedIds.count > 500 { deletedIds = [id] }
        let key = WAJID.normalized(chat)
        let keys = conversations[key] != nil ? [key] : Array(conversations.keys)
        for chatKey in keys {
            guard var conversation = conversations[chatKey],
                  let index = conversation.messages.firstIndex(where: { $0.id == id }) else { continue }
            guard !conversation.messages[index].deleted else { return nil }
            conversation.messages[index] = conversation.messages[index].withdrawn()
            conversations[chatKey] = conversation
            return chatKey
        }
        return nil
    }

    /// Whether Nook deleted this message for everyone.
    func wasDeleted(_ id: String) -> Bool { deletedIds.contains(id) }

    /// The conversations the pill lists: quiet chats (a muted group, status updates, a channel, a chat you muted)
    /// stay out of it unless something in them mentions you.
    func visible(filters: WAFilters) -> [WAConversation] {
        sorted.filter(filters.isVisible)
    }

    /// Unread messages in the conversations the pill shows (a muted group's quiet messages
    /// and an ignored chat can't be opened, so they don't count).
    func visibleUnread(filters: WAFilters) -> Int {
        visible(filters: filters).reduce(0) { $0 + $1.unread }
    }

    /// A chat dropped from the inbox (the user ignores it).
    mutating func remove(_ chat: String) {
        conversations[WAJID.normalized(chat)] = nil
    }

    mutating func markRead(_ chat: String) {
        conversations[WAJID.normalized(chat)]?.unread = 0
    }

    /// "Mark as unread", in Nook only: the chat shows a badge again, until it is read.
    mutating func markUnread(_ chat: String) {
        let key = WAJID.normalized(chat)
        guard let unread = conversations[key]?.unread, unread == 0 else { return }
        conversations[key]?.unread = 1
    }

    /// History loaded at connection: whether it was read is unknown, so nothing counts as new.
    mutating func markAllRead() {
        for key in conversations.keys { conversations[key]?.unread = 0 }
    }

    /// The chats a gateway that counts unread messages itself (OpenWA) lists as read while Nook still counts something
    /// new in them: read on the phone or in WhatsApp elsewhere, which such a gateway says only through its count. A chat
    /// whose newest message from someone else is newer than the list's entry is left alone: the list is behind on it.
    /// `carried` gives what a chat still counts from before Nook restarted.
    func readInGateway(_ chats: [WAChatInfo], carried: (String) -> WAUnreadCarry?) -> [String] {
        chats.compactMap { chat in
            guard chat.unread == 0 else { return nil }
            let conversation = conversations[chat.jid]
            let carry = carried(chat.jid)
            guard (conversation?.unread ?? 0) + (carry?.count ?? 0) > 0 else { return nil }
            let newest = max(conversation?.messages.last { !$0.fromMe }?.date ?? .distantPast, carry?.last ?? .distantPast)
            return chat.last >= newest ? chat.jid : nil
        }
    }

    mutating func rename(_ chat: String, to name: String) {
        guard !name.isEmpty else { return }
        let key = WAJID.normalized(chat)
        // A saved contact keeps the name you gave them.
        if WAJID.kind(key) == .person, names.name(key) != nil { return }
        conversations[key]?.name = name
    }

    /// New names from your Contacts and the phone's: every private chat with a saved contact is called by it.
    mutating func setNames(_ book: WANameBook) {
        guard book != names else { return }
        names = book
        for (key, conversation) in conversations where WAJID.kind(key) == .person {
            if let saved = book.name(key), saved != conversation.name { conversations[key]?.name = saved }
        }
    }

    /// Everything goes (Nook quits, WhatsApp turned off).
    mutating func clear() {
        conversations = [:]
        seenIds = []
        seenOrder = []
        earlyReceipts = [:]
        deletedIds = []
        pollLedger = WAPollLedger()
        receiptLedger = WAReceiptLedger()
    }

    private func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }
}

/// What may be sent from the notch: a reply, in a conversation already there, one at a time.
enum WAReply {
    enum Refusal: Equatable, Sendable { case empty, tooLong, notAConversation }
    /// The gateways' own cap (OpenWA's send-text takes 4,096 characters at most).
    static let maxLength = 4096

    static func check(_ text: String, to chat: String, in inbox: WAInbox) -> Refusal? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if trimmed.count > maxLength { return .tooLong }
        // Never a new chat, never a list of recipients: only a conversation that wrote to you.
        guard inbox.conversations[WAJID.normalized(chat)] != nil else { return .notAConversation }
        return nil
    }
}

// MARK: - The webhook's HTTP request

/// One HTTP request read from the local socket: enough of HTTP/1.1 for a gateway's webhook.
struct WAHTTPRequest: Equatable, Sendable {
    var method: String
    var path: String
    /// Lowercased names.
    var headers: [String: String]
    var body: Data

    enum Parse: Equatable { case incomplete, invalid, done(WAHTTPRequest) }

    /// Parses what arrived so far; `.incomplete` until the whole body is there.
    static func parse(_ data: Data, maxBody: Int = 1_000_000) -> Parse {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 16_384 ? .invalid : .incomplete
        }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return .invalid }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= maxBody else { return .invalid }
        let bodyStart = end.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return .incomplete }
        let body = data[bodyStart..<(bodyStart + length)]
        return .done(WAHTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body)))
    }

    static func response(_ status: Int, _ reason: String) -> Data {
        Data("HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
}

// MARK: - Hex

extension Data {
    var waHex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Compares two strings in constant time (signatures).
func waConstantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var diff: UInt8 = 0
    for i in x.indices { diff |= x[i] ^ y[i] }
    return diff == 0
}

enum WAGatewayKind: String, CaseIterable, Sendable {
    case gowa, openwa

    var name: String {
        switch self {
        case .gowa: return "GOWA"
        case .openwa: return "OpenWA"
        }
    }
    var defaultURL: String {
        switch self {
        case .gowa: return "http://127.0.0.1:3000"
        case .openwa: return "http://127.0.0.1:2785"
        }
    }
    /// The header carrying the webhook's HMAC-SHA256 ("sha256=<hex>"), lowercased.
    var signatureHeader: String {
        switch self {
        case .gowa: return "x-hub-signature-256"
        case .openwa: return "x-openwa-signature"
        }
    }
}

/// What one webhook delivery holds for Nook.
/// One person typing in a chat, or no longer: `from` is who, `name` how they are called (empty when the gateway does
/// not say).
struct WATyping: Equatable, Sendable {
    var from: String
    var name: String = ""
    var active: Bool
    var recording: Bool = false
}

enum WAWebhookEvent: Equatable, Sendable {
    case message(WAMessage)
    /// Your own messages reached the phone or were read: their ticks move.
    case receipt(ids: [String], chat: String, status: WAReceipt)
    /// One group member has your messages, or read them: the message's info says so, and its ticks move once everyone has.
    case memberReceipt(ids: [String], chat: String, member: String, status: WAReceipt)
    /// You read the chat on the phone (or another linked device): it is read here too.
    case readElsewhere(chat: String)
    /// People in a chat started or stopped typing (or recording a voice message).
    case typing(chat: String, people: [WATyping])
    /// Someone (you too, from the phone) put an emoji on a message, or took it back (an empty emoji).
    case reaction(chat: String, message: String, emoji: String, sender: String, fromMe: Bool)
    /// Someone (you too, from the phone) changed a message's text.
    case edited(chat: String, message: String, text: String)
    /// Someone (you too, from the phone) deleted a message for everyone.
    case revoked(chat: String, message: String)
    /// A valid delivery Nook has no use for (a revoked message, a test ping…).
    case ignored
}

/// Polls kept by the GOWA that Nook runs on this Mac, read from its own databases. GOWA leaves polls out of a chat's
/// history (`GET /chat/{jid}/messages` only has messages with text or a file), so a poll that came while the live feed
/// was down, or before Nook started, would never show. Its `chatstorage.db` keeps each poll's question and options
/// (`poll_definitions`, GOWA 9.3 and later); WhatsApp's session database next to it (`whatsapp.db`) says who sent it
/// (`whatsmeow_message_secrets`) and their name. The votes are kept nowhere: such a poll shows without counts.
enum WAGOWAStoredPolls {
    struct Stored: Equatable {
        var id: String
        var chat: String
        var date: Date
        var poll: WAPoll
    }

    /// The newest `limit` polls of these chats.
    static func pollsSQL(chats: [String], limit: Int) -> String {
        """
        SELECT poll_message_id AS id, chat_jid AS chat, question, options_json AS options,
               selectable_option_count AS selectable, created_at AS created
        FROM poll_definitions WHERE chat_jid IN (\(list(chats))) ORDER BY created_at DESC LIMIT \(limit)
        """
    }

    /// Who sent these messages, with the name WhatsApp gave them (a member known by their @lid through their number).
    static func sendersSQL(ids: [String]) -> String {
        """
        SELECT s.message_id AS id, s.sender_jid AS sender,
               COALESCE(NULLIF(c.full_name, ''), NULLIF(c.push_name, ''), NULLIF(p.full_name, ''), NULLIF(p.push_name, ''), '') AS name
        FROM whatsmeow_message_secrets s
        LEFT JOIN whatsmeow_contacts c ON c.our_jid = s.our_jid AND c.their_jid = s.sender_jid
        LEFT JOIN whatsmeow_lid_map m ON s.sender_jid = m.lid || '@lid'
        LEFT JOIN whatsmeow_contacts p ON p.our_jid = s.our_jid AND p.their_jid = m.pn || '@s.whatsapp.net'
        WHERE s.message_id IN (\(list(ids)))
        """
    }

    /// This account, by its number and its @lid.
    static let deviceSQL = "SELECT jid, COALESCE(lid, '') AS lid FROM whatsmeow_device"

    private static func list(_ values: [String]) -> String {
        values.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
    }

    /// The rows of `pollsSQL`; a row without an id or a question is left out.
    static func polls(_ rows: [[String: Any]]) -> [Stored] {
        rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty, let chat = row["chat"] as? String, !chat.isEmpty,
                  let question = row["question"] as? String, !question.isEmpty,
                  let date = (row["created"] as? String).flatMap(Self.date) else { return nil }
            let json = (row["options"] as? String).flatMap { $0.data(using: .utf8) }
            let list = json.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [Any] ?? []
            let options = list.compactMap { option -> String? in
                ((option as? [String: Any])?["name"] as? String) ?? (option as? String)
            }
            // 0 is "any number", 1 is one answer.
            let selectable = (row["selectable"] as? NSNumber)?.intValue ?? 1
            return Stored(id: id, chat: chat, date: date,
                          poll: WAPoll(question: question, options: options, multiple: selectable != 1, counted: false))
        }
    }

    /// The polls as messages: sent by the one `senders` names (yours when that is this account), else by the chat.
    static func messages(_ polls: [Stored], senders: [[String: Any]], device: [String: Any]?) -> [WAMessage] {
        var from: [String: (jid: String, name: String)] = [:]
        for row in senders {
            guard let id = row["id"] as? String, let jid = row["sender"] as? String, !jid.isEmpty else { continue }
            from[id] = (jid, (row["name"] as? String) ?? "")
        }
        let own = [device?["jid"] as? String, device?["lid"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        return polls.map { stored in
            let sender = from[stored.id]
            let mine = sender.map { sender in own.contains { WAJID.sameUser($0, sender.jid) } } ?? false
            let jid = sender?.jid ?? stored.chat
            var name = sender?.name ?? ""
            if name.isEmpty, !mine, WAJID.isGroup(stored.chat), WAJID.kind(jid) == .person, !jid.hasSuffix("@lid") {
                name = WAJID.displayNumber(jid)
            }
            var message = WAMessage(id: stored.id, chat: stored.chat, sender: jid, senderName: mine ? "" : name,
                                    text: "", media: .none, date: stored.date, fromMe: mine)
            message.poll = stored.poll
            return message
        }
    }

    /// A time as GOWA's SQLite driver writes it: "2026-10-22 13:02:54.123456789+02:00", or "… +0200 CEST", or RFC 3339.
    static func date(_ text: String) -> Date? {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard s.count >= 19, let base = plain.date(from: String(s.prefix(19)).replacingOccurrences(of: "T", with: " ")) else {
            return nil
        }
        var rest = s.dropFirst(19)
        var fraction: TimeInterval = 0
        if rest.first == "." {
            let digits = rest.dropFirst().prefix(while: \.isNumber)
            fraction = TimeInterval("0." + String(digits)) ?? 0
            rest = rest.dropFirst(1 + digits.count)
        }
        rest = rest.drop(while: { $0 == " " })
        var offset: TimeInterval = 0
        if let sign = rest.first, sign == "+" || sign == "-" {
            let digits = String(rest.dropFirst().prefix(while: { $0.isNumber || $0 == ":" }).filter(\.isNumber))
            if digits.count == 4, let hours = Int(digits.prefix(2)), let minutes = Int(digits.suffix(2)) {
                offset = TimeInterval(hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
            }
        }
        return base.addingTimeInterval(fraction - offset)
    }

    /// "2026-10-22 13:02:54", read as UTC.
    private static let plain: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

enum WAWebhook {
    /// "sha256=<lowercase hex>" of HMAC-SHA256(secret, body): what both gateways send.
    static func signature(body: Data, secret: String) -> String {
        "sha256=" + waHMACSHA256(key: Data(secret.utf8), message: body).waHex
    }

    /// True when the delivery carries the signature `secret` gives, over the raw body bytes.
    static func verify(kind: WAGatewayKind, headers: [String: String], body: Data, secret: String) -> Bool {
        guard !secret.isEmpty, let sent = headers[kind.signatureHeader], sent.hasPrefix("sha256=") else { return false }
        return waConstantTimeEqual(sent, signature(body: body, secret: secret))
    }

    /// Parses one delivery. nil when it isn't JSON at all. `me` is this account's JID or number,
    /// to tell a mention of you (GOWA also gives it in the delivery itself).
    static func parse(kind: WAGatewayKind, body: Data, me: String? = nil) -> WAWebhookEvent? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        switch kind {
        case .gowa:   return parseGOWA(json, me: me)
        case .openwa: return parseOpenWA(json, me: me)
        }
    }

    // MARK: GOWA

    /// `{"event":"message","device_id":"<own JID>","payload":{id, chat_id, from, from_name,
    /// sender_display_name, timestamp (RFC3339), is_from_me, body, image|video|audio|document|…}}`
    private static func parseGOWA(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        if json["event"] as? String == "message.ack" { return parseGOWAReceipt(json, me: me ?? (json["device_id"] as? String)) }
        if json["event"] as? String == "message.reaction" { return parseGOWAReaction(json) }
        if json["event"] as? String == "chat_presence" { return parseGOWAPresence(json) }
        if json["event"] as? String == "group.participants" { return parseGOWAMembers(json, me: me ?? (json["device_id"] as? String)) }
        if json["event"] as? String == "group.info" { return parseGOWAGroupInfo(json, me: me ?? (json["device_id"] as? String)) }
        if ["message.edited", "message.revoked", "message.deleted"].contains(json["event"] as? String ?? "") {
            guard let p = json["payload"] as? [String: Any], let chat = nonEmpty(p["chat_id"]) ?? nonEmpty(p["revoked_chat"]) else {
                return .ignored
            }
            return gowaChange(json, payload: p, chat: chat) ?? .ignored
        }
        guard json["event"] as? String == "message",
              let p = json["payload"] as? [String: Any],
              let id = p["id"] as? String, !id.isEmpty,
              let chat = p["chat_id"] as? String, !chat.isEmpty else { return .ignored }
        if let change = gowaChange(json, payload: p, chat: chat) { return change }
        if WAPollData.isChange(p["poll"]) { return .ignored }
        // A reaction some GOWA versions send as a message: it goes on the message it is about, never in a bubble.
        if let reaction = gowaReaction(p, chat: chat) { return reaction }
        let from = (p["from"] as? String) ?? chat
        let text = (p["body"] as? String) ?? ""
        let mine = me ?? (json["device_id"] as? String)
        var message = WAMessage(
            id: id, chat: chat, sender: from,
            senderName: nonEmpty(p["sender_display_name"]) ?? nonEmpty(p["from_name"]) ?? "",
            text: text, media: gowaMedia(p),
            date: ChatJSON.date(p["timestamp"]) ?? Date(),
            fromMe: p["is_from_me"] as? Bool ?? false)
        let poll = WAPollData.gowa(p["poll"])
        if poll.poll != nil || poll.vote != nil {
            // The poll shows as itself, a vote moves its counts: neither is a text or an attachment.
            message.poll = poll.poll
            message.pollVote = poll.vote
            message.media = .none
            message.text = ""
        }
        message.mentionsMe = WAJID.isGroup(chat) && WAMention.textMentions(text, me: mine)
        message.replyTo = nonEmpty(p["replied_to_id"])
        message.quotedText = nonEmpty(p["quoted_body"])
        return .message(message)
    }

    /// A message changed or deleted for everyone, as GOWA passes WhatsApp's protocol message on: `action:
    /// "message_edited"` with `edited_text`, or `action: "message_revoked"` with `revoked_message_id` (newer versions
    /// name the event itself `message.edited` / `message.revoked`). The message it is about goes by its own id
    /// (`original_message_id`, `revoked_message_id`…). Nil for any other message.
    static func gowaChange(_ json: [String: Any], payload p: [String: Any], chat: String) -> WAWebhookEvent? {
        let event = (json["event"] as? String) ?? ""
        let action = nonEmpty(p["action"]) ?? nonEmpty(json["action"]) ?? ""
        let chatID = nonEmpty(p["revoked_chat"]) ?? chat
        if action == "message_revoked" || event == "message.revoked" || event == "message.deleted" {
            guard let target = nonEmpty(p["revoked_message_id"]) ?? nonEmpty(p["original_message_id"])
                    ?? nonEmpty(p["deleted_message_id"]) ?? nonEmpty(p["id"]) else { return .ignored }
            return .revoked(chat: chatID, message: target)
        }
        if action == "message_edited" || event == "message.edited" {
            guard let target = nonEmpty(p["original_message_id"]) ?? nonEmpty(p["edited_message_id"]) ?? nonEmpty(p["id"]),
                  let text = nonEmpty(p["edited_text"]) ?? nonEmpty(p["body"]) else { return .ignored }
            return .edited(chat: chatID, message: target, text: text)
        }
        return nil
    }

    /// `{"event":"group.participants","timestamp","payload":{chat_id, type: "join"|"leave"|"promote"|"demote", jids}}`:
    /// people came into a group (added, or through its link) or went out of it (left, or removed). GOWA says neither who
    /// did it nor which of the two, so the line says only that they came or are gone. Promotions to admin are no line.
    private static func parseGOWAMembers(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let p = json["payload"] as? [String: Any], let chat = nonEmpty(p["chat_id"]),
              let type = p["type"] as? String else { return .ignored }
        let jids = (p["jids"] as? [String] ?? []).filter { !$0.isEmpty }
        guard !jids.isEmpty else { return .ignored }
        let date = ChatJSON.date(json["timestamp"]) ?? ChatJSON.date(p["timestamp"]) ?? Date()
        switch type {
        case "join", "leave":
            return .message(.membership(chat: chat, type == "join" ? .joined : .gone, by: nil, people: jids, date: date, me: me))
        case "promote", "demote":
            // Made admin or no longer: a line of its own, also without who did it.
            return .message(.groupChange(chat: chat, type == "promote" ? .promoted : .demoted, by: nil, people: jids,
                                         date: date, me: me))
        default:
            return .ignored
        }
    }

    /// `{"event":"group.info","timestamp","payload":{chat_id, name, name_set_by}}`: the group got a new name, from
    /// `name_set_by` when WhatsApp says.
    private static func parseGOWAGroupInfo(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let p = json["payload"] as? [String: Any], let chat = nonEmpty(p["chat_id"]), let name = nonEmpty(p["name"]) else {
            return .ignored
        }
        let date = ChatJSON.date(json["timestamp"]) ?? Date()
        return .message(.groupChange(chat: chat, .renamed, by: nonEmpty(p["name_set_by"]), text: name, date: date, me: me))
    }

    /// `{"event":"chat_presence","payload":{from, sender_display_name, chat_id, state: "composing"|"paused", media: ""|"audio",
    /// is_group}}`: WhatsApp only sends it while this device says it is online (`WhatsAppProvider.setOnline`).
    /// In a private chat GOWA gives `chat_id` as WhatsApp sent it, mostly the person's @lid, but `from` as their number
    /// (as it names that chat everywhere else): the chat is the person who types, by their number.
    private static func parseGOWAPresence(_ json: [String: Any]) -> WAWebhookEvent {
        guard let p = json["payload"] as? [String: Any], var chat = nonEmpty(p["chat_id"]) else { return .ignored }
        if !WAJID.isGroup(chat), let from = nonEmpty(p["from"]) { chat = from }
        return .typing(chat: chat, people: [WATyping(from: nonEmpty(p["from"]) ?? chat, name: nonEmpty(p["sender_display_name"]) ?? "",
                                                     active: p["state"] as? String == "composing",
                                                     recording: p["media"] as? String == "audio")])
    }

    /// `{"event":"message.reaction","payload":{id, chat_id, from, is_from_me, reaction, reacted_message_id}}`; an empty
    /// `reaction` takes it back.
    private static func parseGOWAReaction(_ json: [String: Any]) -> WAWebhookEvent {
        guard let p = json["payload"] as? [String: Any],
              let chat = nonEmpty(p["chat_id"]), let target = nonEmpty(p["reacted_message_id"]) else { return .ignored }
        let fromMe = p["is_from_me"] as? Bool ?? false
        return .reaction(chat: chat, message: target, emoji: (p["reaction"] as? String) ?? "",
                         sender: nonEmpty(p["from"]) ?? (fromMe ? "" : chat), fromMe: fromMe)
    }

    /// A reaction inside a `message` event: `reaction: {message: emoji, id: target}`, or `reaction: emoji` with
    /// `reacted_message_id`. Nil for any other message.
    private static func gowaReaction(_ p: [String: Any], chat: String) -> WAWebhookEvent? {
        let fromMe = p["is_from_me"] as? Bool ?? false
        let sender = nonEmpty(p["from"]) ?? (fromMe ? "" : chat)
        if let reaction = p["reaction"] as? [String: Any] {
            guard let target = nonEmpty(reaction["id"]) ?? nonEmpty(p["reacted_message_id"]) else { return .ignored }
            return .reaction(chat: chat, message: target, emoji: (reaction["message"] as? String) ?? "", sender: sender, fromMe: fromMe)
        }
        guard p["reaction"] != nil || p["reacted_message_id"] != nil else { return nil }
        guard let target = nonEmpty(p["reacted_message_id"]) else { return .ignored }
        return .reaction(chat: chat, message: target, emoji: (p["reaction"] as? String) ?? "", sender: sender, fromMe: fromMe)
    }

    /// `{"event":"message.ack","payload":{ids, chat_id, from, sender_id, receipt_type: "delivered"|"read"|"played"|…}}`.
    /// A group sends one per member (`sender_id`, or `from` as "<member> in <group>"), while WhatsApp's own ticks wait
    /// for every member: each one moves that member only. Your own reads of incoming messages on another device (the
    /// phone, WhatsApp on this Mac, WhatsApp Web) have no ticks: the chat is read. They come as `read-self` while your
    /// read receipts are off, and as a `read` from yourself (`from` is your own number) while they are on.
    private static func parseGOWAReceipt(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let p = json["payload"] as? [String: Any],
              let chat = p["chat_id"] as? String, !chat.isEmpty,
              let type = p["receipt_type"] as? String else { return .ignored }
        if type == "read-self" || type == "played-self" { return .readElsewhere(chat: chat) }
        let from = nonEmpty(p["from"]).map { from in
            from.range(of: " in ").map { String(from[..<$0.lowerBound]) } ?? from
        }
        if type == "read" || type == "played", let me, let from, WAJID.sameUser(from, me), !WAJID.sameUser(chat, me) {
            return .readElsewhere(chat: chat)
        }
        guard !type.hasSuffix("-self"),
              let ids = (p["ids"] as? [String])?.filter({ !$0.isEmpty }), !ids.isEmpty,
              let status = WAReceipt(status: type), status >= .delivered else { return .ignored }
        guard WAJID.isGroup(chat) else { return .receipt(ids: ids, chat: chat, status: status) }
        guard let member = nonEmpty(p["sender_id"]) ?? from, member != chat, !WAJID.isGroup(member) else { return .ignored }
        return .memberReceipt(ids: ids, chat: chat, member: member, status: status)
    }

    /// GOWA puts each media under its own key; only the label matters to Nook.
    static func gowaMedia(_ p: [String: Any]) -> WAMedia {
        if p["image"] != nil { return .image }
        if let video = p["video"] { return isGIF(video as? [String: Any]) ? .gif : .video }
        if p["video_note"] != nil { return .video }
        if p["audio"] != nil { return .voice(seconds: nil) }
        if let doc = p["document"] {
            return .document(name: (doc as? [String: Any]).flatMap { nonEmpty($0["filename"]) })
        }
        if p["sticker"] != nil { return .sticker }
        if p["location"] != nil || p["live_location"] != nil { return .location }
        if p["contact"] != nil || p["contacts_array"] != nil { return .contact }
        if p["poll"] != nil { return .other }
        return .none
    }

    // MARK: OpenWA

    /// `{"event":"message.received"|"message.sent","sessionId","data":{id, from, to, chatId, author,
    /// body, type, timestamp (epoch s), fromMe, isGroup, mentionedIds, contact{name, pushName}, media{filename}}}`
    private static func parseOpenWA(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        let event = json["event"] as? String
        if event == "message.ack" || event == "message.failed" || event == "message.receipt" { return parseOpenWAReceipt(json) }
        if event == "presence.update" { return parseOpenWAPresence(json) }
        if event == "message.reaction" { return parseOpenWAReaction(json, me: me) }
        if event == "group.join" || event == "group.leave" { return parseOpenWAMembers(json, me: me) }
        if event == "group.update" { return parseOpenWAGroupUpdate(json, me: me) }
        if let change = openwaChange(json) { return change }
        guard event == "message.received" || event == "message.sent",
              let d = json["data"] as? [String: Any],
              let id = d["id"] as? String, !id.isEmpty,
              let chat = (d["chatId"] as? String) ?? (d["from"] as? String), !chat.isEmpty else { return .ignored }
        let type = (d["type"] as? String) ?? "text"
        guard type != "revoked", type != "reaction" else { return .ignored }
        let fromMe = (d["fromMe"] as? Bool) ?? (event == "message.sent")
        let contact = d["contact"] as? [String: Any]
        let media = d["media"] as? [String: Any]
        var message = WAMessage(
            id: id, chat: chat,
            sender: nonEmpty(d["author"]) ?? (d["from"] as? String) ?? chat,
            senderName: nonEmpty(contact?["name"]) ?? nonEmpty(contact?["pushName"]) ?? "",
            text: (d["body"] as? String) ?? "",
            media: openwaMedia(type, filename: nonEmpty(media?["filename"]), gif: isGIF(d) || isGIF(media)),
            date: ChatJSON.epoch(seconds: d["timestamp"]) ?? Date(),
            fromMe: fromMe)
        if let poll = WAPollData.openwa(d["poll"]) {
            message.poll = poll
            message.media = .none
            message.text = ""
        }
        let isGroup = (d["isGroup"] as? Bool) ?? WAJID.isGroup(chat)
        if isGroup, let mine = me {
            let ids = (d["mentionedIds"] as? [String]) ?? []
            message.mentionsMe = ids.contains { WAJID.sameUser($0, mine) } || WAMention.textMentions(message.text, me: mine)
        }
        let quoted = d["quotedMessage"] as? [String: Any]
        message.replyTo = nonEmpty(quoted?["id"])
        message.quotedText = nonEmpty(quoted?["body"])
        return .message(message)
    }

    /// A message changed or deleted for everyone: `message.edited` (`data: {id, chatId, body|newBody}`), and
    /// `message.revoked` or a message of `type: "revoked"` (`data: {id, chatId}`), the id the message's own. Nil for
    /// any other delivery.
    static func openwaChange(_ json: [String: Any]) -> WAWebhookEvent? {
        let event = (json["event"] as? String) ?? ""
        guard let d = json["data"] as? [String: Any] else { return nil }
        let chat = nonEmpty(d["chatId"]) ?? nonEmpty(d["from"])
        let target = nonEmpty(d["messageId"]) ?? nonEmpty(d["id"])
        if event == "message.edited" || event == "message.edit" {
            guard let chat, let target, let text = nonEmpty(d["newBody"]) ?? nonEmpty(d["body"]) else { return .ignored }
            return .edited(chat: chat, message: target, text: text)
        }
        let revokedType = (event == "message.received" || event == "message.sent") && d["type"] as? String == "revoked"
        if event == "message.revoked" || event == "message.deleted" || revokedType {
            guard let chat, let target = nonEmpty(d["revokedMessageId"]) ?? target else { return .ignored }
            return .revoked(chat: chat, message: target)
        }
        return nil
    }

    /// `{"event":"group.join"|"group.leave","data":{groupId, actorId?, participantIds, timestamp}}`: people added to a
    /// group or joining it, or leaving it or removed from it; `actorId` is the admin who added or removed them, when
    /// OpenWA knows.
    private static func parseOpenWAMembers(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let d = json["data"] as? [String: Any], let chat = nonEmpty(d["groupId"]) ?? nonEmpty(d["chatId"]) else { return .ignored }
        let people = (d["participantIds"] as? [String] ?? []).filter { !$0.isEmpty }
        guard !people.isEmpty else { return .ignored }
        let actor = nonEmpty(d["actorId"])
        let joined = json["event"] as? String == "group.join"
        let date = ChatJSON.epoch(seconds: d["timestamp"]) ?? ChatJSON.date(d["timestamp"]) ?? Date()
        return .message(.membership(chat: chat, joined ? .added : .removed, by: actor, people: people, date: date, me: me))
    }

    /// `{"event":"group.update","data":{groupId, actorId?, changes: {subject?, description?, announce?, locked?},
    /// timestamp}}`: the group's name, description or settings changed. One line for the first change it names.
    private static func parseOpenWAGroupUpdate(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let d = json["data"] as? [String: Any], let chat = nonEmpty(d["groupId"]) ?? nonEmpty(d["chatId"]),
              let changes = d["changes"] as? [String: Any] else { return .ignored }
        let actor = nonEmpty(d["actorId"])
        let date = ChatJSON.epoch(seconds: d["timestamp"]) ?? ChatJSON.date(d["timestamp"]) ?? Date()
        if let subject = nonEmpty(changes["subject"]) {
            return .message(.groupChange(chat: chat, .renamed, by: actor, text: subject, date: date, me: me))
        }
        if let description = changes["description"] {
            return .message(.groupChange(chat: chat, .described, by: actor, text: (description as? String) ?? "", date: date, me: me))
        }
        if let announce = changes["announce"] as? Bool {
            return .message(.groupChange(chat: chat, announce ? .adminsOnly : .everyone, by: actor, date: date, me: me))
        }
        return .ignored
    }

    /// `{"event":"message.reaction","data":{messageId, chatId, reaction, senderId}}`; an empty `reaction` takes it back.
    /// `{"event":"presence.update","data":{chatId, participants: [{id, state: available|unavailable|composing|recording|
    /// paused}]}}`, for the chats Nook subscribed to (`WhatsAppProvider.setOnline`). Coming online or going offline says
    /// nothing of typing: it ends it.
    private static func parseOpenWAPresence(_ json: [String: Any]) -> WAWebhookEvent {
        guard let d = json["data"] as? [String: Any], let chat = nonEmpty(d["chatId"]) else { return .ignored }
        let people = (d["participants"] as? [[String: Any]] ?? []).compactMap { person -> WATyping? in
            guard let id = nonEmpty(person["id"]) else { return nil }
            let state = person["state"] as? String
            return WATyping(from: id, active: state == "composing" || state == "recording", recording: state == "recording")
        }
        return people.isEmpty ? .ignored : .typing(chat: chat, people: people)
    }

    private static func parseOpenWAReaction(_ json: [String: Any], me: String?) -> WAWebhookEvent {
        guard let d = json["data"] as? [String: Any],
              let chat = nonEmpty(d["chatId"]), let target = nonEmpty(d["messageId"]) else { return .ignored }
        let sender = nonEmpty(d["senderId"]) ?? chat
        let fromMe = d["fromMe"] as? Bool ?? me.map { WAJID.sameUser(sender, $0) } ?? false
        return .reaction(chat: chat, message: target, emoji: (d["reaction"] as? String) ?? "", sender: sender, fromMe: fromMe)
    }

    /// `{"event":"message.ack"|"message.failed","data":{id, messageId, status, ack, chatId?}}`. OpenWA only moves a
    /// group message past one tick when WhatsApp itself does.
    private static func parseOpenWAReceipt(_ json: [String: Any]) -> WAWebhookEvent {
        guard let d = json["data"] as? [String: Any],
              let id = nonEmpty(d["messageId"]) ?? nonEmpty(d["id"]),
              let status = (d["status"] as? String).flatMap(WAReceipt.init(status:))
                ?? ChatJSON.number(d["ack"]).flatMap({ WAReceipt(ack: Int($0)) }) else { return .ignored }
        let chat = (d["chatId"] as? String) ?? ""
        // In a group OpenWA's ack is the whole group's, as WhatsApp's own ticks; one naming a member is that member's.
        if WAJID.isGroup(chat), let member = nonEmpty(d["participant"]), status >= .delivered {
            return .memberReceipt(ids: [id], chat: chat, member: member, status: status)
        }
        return .receipt(ids: [id], chat: chat, status: status)
    }

    /// Whether a gateway's video is one WhatsApp loops (a GIF), when the gateway says so: WhatsApp's own
    /// `gifPlayback`, under any of the names gateways give it. Nil or silent: a plain video.
    static func isGIF(_ fields: [String: Any]?) -> Bool {
        guard let fields else { return false }
        return ["gif_playback", "gifPlayback", "is_gif", "isGif"].contains { fields[$0] as? Bool == true }
    }

    /// OpenWA's `type` (text|image|video|audio|voice|document|sticker|location|contact|poll|…); `gif` when it says a
    /// video is a GIF.
    static func openwaMedia(_ type: String, filename: String? = nil, gif: Bool = false) -> WAMedia {
        switch type {
        case "text", "":  return .none
        case "image":     return .image
        case "gif":       return .gif
        case "video":     return gif ? .gif : .video
        case "audio":     return .audio(seconds: nil)
        case "voice":     return .voice(seconds: nil)
        case "document":  return .document(name: filename)
        case "sticker":   return .sticker
        case "location":  return .location
        case "contact":   return .contact
        default:          return .other
        }
    }
}

// MARK: - REST answers (status, QR, polling)

/// What a gateway says of the WhatsApp link.
struct WAStatus: Equatable, Sendable {
    enum Link: Equatable, Sendable {
        /// Logged in and online.
        case connected
        /// Waiting for the QR to be scanned.
        case needsQR
        /// Logged in but offline, starting, or anything in between.
        case connecting
    }
    var link: Link
    /// This account's JID or number, once logged in.
    var me: String?
}

/// A WhatsApp channel you follow (a newsletter, `…@newsletter`): its name and, when the gateway says, where its picture is.
struct WAChannel: Equatable, Sendable {
    var jid: String
    var name: String
    var picture: URL?
}

/// A chat's picture (a person's profile photo, a group's) as the gateways name it: an address on WhatsApp's own picture
/// server. Nook fetches it from there only, never with the gateway's credentials.
enum WAAvatar {
    /// The picture's address in a gateway's answer: GOWA's `{"results": {"url"}}`, OpenWA's `{"url"}`. Nil when the
    /// chat has no picture (or hides it), and for any address that is not WhatsApp's own picture server.
    static func url(_ data: Data) -> URL? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let raw = ((json["results"] as? [String: Any])?["url"] as? String) ?? (json["url"] as? String)
        guard let raw, let url = URL(string: raw), isWhatsApp(url) else { return nil }
        return url
    }

    /// GOWA's `/user/my/newsletters`: `{"results": {"data": [{id, thread_metadata: {name: {text}, preview|picture:
    /// {url, direct_path}}}]}}`. A picture named only by its path is on WhatsApp's media server.
    static func gowaChannels(_ data: Data) -> [WAChannel] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = (json["results"] as? [String: Any])?["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { channel in
            guard let id = channel["id"] as? String, !id.isEmpty else { return nil }
            let meta = channel["thread_metadata"] as? [String: Any] ?? [:]
            let name = ((meta["name"] as? [String: Any])?["text"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            let picture = [meta["preview"], meta["picture"]].compactMap { $0 as? [String: Any] }.lazy.compactMap { picture -> URL? in
                if let url = (picture["url"] as? String).flatMap(URL.init(string:)), isWhatsApp(url) { return url }
                guard let path = picture["direct_path"] as? String, path.hasPrefix("/") else { return nil }
                return URL(string: "https://mmg.whatsapp.net" + path)
            }.first
            return WAChannel(jid: id, name: name, picture: picture)
        }
    }

    /// OpenWA's `/channels`: a bare array of `{id, name}` (it gives no picture).
    static func openwaChannels(_ data: Data) -> [WAChannel] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []).compactMap { channel in
            guard let id = channel["id"] as? String, !id.isEmpty else { return nil }
            return WAChannel(jid: id, name: ((channel["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces), picture: nil)
        }
    }

    /// `https://pps.whatsapp.net/…` (and WhatsApp's other picture hosts), nothing else.
    static func isWhatsApp(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "whatsapp.net" || host.hasSuffix(".whatsapp.net")
    }
}

enum WAGOWA {
    /// The webhook events Nook asks GOWA for: messages, their ticks and emoji, who is typing, a message edited or
    /// deleted for everyone, and people coming and going in a group (newer GOWA versions send the last three only when
    /// asked by name). `webhookEventsBefore` is what a GOWA that refuses one of those names is asked for instead; it
    /// still says edits and deletions inside `message`.
    static let webhookEvents = "message,message.ack,message.reaction,chat_presence,message.edited,message.revoked,message.deleted,group.participants"
    static let webhookEventsBefore = "message,message.ack,message.reaction,chat_presence"

    /// Removes the files under `statics/media` and `statics/senditems` not modified within `age`, and the folders that
    /// leaves empty. Returns how many files went.
    @discardableResult
    static func pruneStatics(_ statics: URL, olderThan age: TimeInterval, now: Date = Date()) -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey]
        var removed = 0
        for name in ["media", "senditems"] {
            let root = statics.appendingPathComponent(name, isDirectory: true)
            guard let items = fm.enumerator(at: root, includingPropertiesForKeys: keys) else { continue }
            var folders: [URL] = []
            for case let item as URL in items {
                guard let values = try? item.resourceValues(forKeys: Set(keys)) else { continue }
                if values.isDirectory == true { folders.append(item); continue }
                guard values.isRegularFile == true, let date = values.contentModificationDate,
                      now.timeIntervalSince(date) > age, (try? fm.removeItem(at: item)) != nil else { continue }
                removed += 1
            }
            // Deepest first, so a chat's folder empties after its date folders did.
            for folder in folders.sorted(by: { $0.path.count > $1.path.count })
            where (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? fm.removeItem(at: folder)
            }
        }
        return removed
    }

    /// GOWA's envelope: `{code, message, results}` (no "status": the HTTP code says it).
    static func results(_ data: Data) -> Any? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["results"]
    }

    /// `GET /devices` → `results: [{id, phone_number, display_name, state, jid, created_at}]`.
    /// The device Nook uses: `id` when an account names its own (nil when the gateway has none by that id yet); else a
    /// logged-in one first, else the first one, of those no other account uses (`excluding`). `asleep`: GOWA kept the
    /// device's session (it has its JID) but is not connected with it, see `WAGOWA.asleep`.
    static func device(_ data: Data, id wanted: String? = nil,
                       excluding: Set<String> = []) -> (id: String, status: WAStatus, asleep: Bool)? {
        guard let all = results(data) as? [[String: Any]] else { return nil }
        let list = wanted.map { wanted in all.filter { $0["id"] as? String == wanted } }
            ?? all.filter { !excluding.contains($0["id"] as? String ?? "") }
        guard !list.isEmpty else { return nil }
        let pick = list.first { $0["state"] as? String == "logged_in" } ?? list[0]
        guard let id = pick["id"] as? String, !id.isEmpty else { return nil }
        let jid = nonEmpty(pick["jid"])
        let link: WAStatus.Link
        switch pick["state"] as? String {
        case "logged_in": link = .connected
        case "connecting", "connected": link = jid == nil ? .needsQR : .connecting
        default: link = jid == nil ? .needsQR : .connecting
        }
        return (id, WAStatus(link: link, me: jid), asleep(state: pick["state"] as? String, jid: jid))
    }

    /// A device whose session GOWA kept but which is not connected: GOWA dials its devices once, two seconds after it
    /// starts, and never again when that failed (no network yet after a restart, the Mac still waking). It stays like that
    /// until something asks (`GET /app/reconnect`); without a JID there is no session and only a QR code helps.
    static func asleep(state: String?, jid: String?) -> Bool {
        jid != nil && (state ?? "disconnected") == "disconnected"
    }

    /// A refused reconnect because GOWA no longer has the device's session ("device … is not logged in (session
    /// deleted)"): only a QR code links it again. Any other refusal (no network yet) is tried again.
    static func sessionGone(_ data: Data) -> Bool {
        let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String ?? ""
        return message.lowercased().contains("session deleted")
    }

    /// Whether Nook wakes an asleep device now: once it has been asleep for `grace` (GOWA's own dial at its start gets
    /// its chance), and `gap` after the last try.
    static func wakesNow(asleepSince: Date, lastWake: Date, now: Date,
                         grace: TimeInterval = 8, gap: TimeInterval = 30) -> Bool {
        now.timeIntervalSince(asleepSince) >= grace && now.timeIntervalSince(lastWake) >= gap
    }

    /// `GET /devices/{id}/login` → `results: {device_id, qr_link, qr_duration}`. The PNG's path,
    /// to fetch from the gateway itself (never from another host the link may name).
    static func qrPath(_ data: Data) -> (path: String, seconds: Int)? {
        guard let r = results(data) as? [String: Any], let link = r["qr_link"] as? String,
              let url = URL(string: link), !url.path.isEmpty else { return nil }
        return (url.path, (r["qr_duration"] as? Int) ?? 30)
    }

    /// `./whatsapp rest` for Nook's "Start GOWA automatically": on this Mac only, on the
    /// URL's port, and media not downloaded on arrival by GOWA itself: Nook asks for the files
    /// it shows (a new photo, sticker or voice message at once, `WhatsAppLink.fetchesOnArrival`;
    /// a video or a document when its bubble comes into view or you open it).
    static func launchArguments(for url: URL) -> [String] {
        ["rest", "--host=127.0.0.1", "--port=\(url.port ?? 3000)", "--auto-download-media=false"]
    }

    /// The PATH Nook starts GOWA with. GOWA runs ffmpeg for every video and GIF it sends, but an app started from the
    /// Finder gets only the system folders, so an ffmpeg from Homebrew was never found: its folders are added after them.
    static func searchPath(_ current: String?) -> String {
        var folders = (current ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
        if folders.isEmpty { folders = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] }
        for folder in ["/opt/homebrew/bin", "/usr/local/bin"] where !folders.contains(folder) { folders.append(folder) }
        return folders.joined(separator: ":")
    }

    /// The error code of a refused call (`ALREADY_LOGGED_IN`, `DEVICE_ID_REQUIRED`…).
    static func errorCode(_ data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["code"] as? String
    }

    /// Why a call was refused, as GOWA words it ("ffmpeg not installed (required for PTT voice notes)"), else its code:
    /// `INTERNAL_SERVER_ERROR` alone says nothing you can act on.
    static func errorReason(_ data: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let message = object?["message"] as? String, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return errorCode(data)
        }
        // GOWA needs ffmpeg for every video and GIF: say how to get it, not only that it is missing.
        if message.lowercased().contains("ffmpeg not installed") { return tr("whatsapp.gowa.needsFFmpeg") }
        return message
    }

    /// How many chats GOWA hands out per call: it refuses a `limit` above 100.
    static let chatPage = 100

    /// Where the page after one of `GET /chats` starts (its `offset`), or nil when that page was the last: a short page,
    /// or the `pagination.total` reached.
    static func nextChatOffset(_ data: Data, offset: Int) -> Int? {
        let count = (((results(data) as? [String: Any])?["data"] as? [Any]) ?? []).count
        let next = offset + count
        guard count >= chatPage else { return nil }
        if let total = ((results(data) as? [String: Any])?["pagination"] as? [String: Any])?["total"] as? Int, next >= total {
            return nil
        }
        return next
    }

    /// `GET /chats` → `results: {data: [{jid, name, last_message_time, …}], pagination}`.
    static func chats(_ data: Data) -> [(jid: String, name: String, last: Date)] {
        guard let r = results(data) as? [String: Any], let list = r["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { c in
            guard let jid = c["jid"] as? String, !jid.isEmpty else { return nil }
            return (jid, (c["name"] as? String) ?? "", ChatJSON.date(c["last_message_time"]) ?? .distantPast)
        }
    }

    /// `GET /group/info?group_id=` → `results: {JID, Name, Participants: [{JID, PhoneNumber, LID, DisplayName, …}]}`
    /// (whatsmeow's GroupInfo): the group's members, each under every id WhatsApp gives them.
    static func members(_ data: Data) -> [WAMember] {
        guard let r = results(data) as? [String: Any] else { return [] }
        return WAMembers.list(r["Participants"] ?? r["participants"])
    }

    /// `GET /group/info` → whatsmeow's GroupInfo, its parts flattened (`Topic`, `TopicSetBy`, `TopicSetAt`,
    /// `GroupCreated`, `OwnerJID`, `IsAnnounce`, `IsLocked`), under `results` or `results.data`: what it says besides
    /// its people.
    static func groupProfile(_ data: Data) -> WAGroupProfile {
        guard var info = results(data) as? [String: Any] else { return WAGroupProfile() }
        if let inner = info["data"] as? [String: Any] { info = inner }
        func field(_ key: String) -> Any? { info[key] ?? info[key.lowercased()] }
        func date(_ key: String) -> Date? {
            // Go's zero time ("0001-01-01T00:00:00Z") means WhatsApp did not say.
            ChatJSON.date(field(key)).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        }
        let topicDeleted = field("TopicDeleted") as? Bool == true
        return WAGroupProfile(about: topicDeleted ? nil : ChatProfile.text(field("Topic") as? String),
                              aboutBy: nonEmpty(field("TopicSetBy")), aboutSince: date("TopicSetAt"),
                              created: date("GroupCreated"), createdBy: nonEmpty(field("OwnerJID")),
                              adminsOnly: field("IsAnnounce") as? Bool, locked: field("IsLocked") as? Bool)
    }

    /// `GET /user/info?phone=` → `results: {verified_name, status, picture_id, devices}` (or a list of them under
    /// `results.data`): their "about" line and, for a business, its verified name.
    static func person(_ data: Data) -> ChatProfile {
        var info = results(data) as? [String: Any] ?? [:]
        if let list = info["data"] as? [[String: Any]], let first = list.first { info = first }
        var profile = ChatProfile(about: ChatProfile.text(info["status"] as? String))
        profile.business = ChatProfile.text(info["verified_name"] as? String)
        return profile
    }

    /// `GET /user/business-profile?phone=` → `results: {email, address, categories: [{name}], business_hours, …}`: a
    /// business's details over what `person` read.
    static func business(_ data: Data, over profile: ChatProfile) -> ChatProfile {
        guard let info = results(data) as? [String: Any] else { return profile }
        var profile = profile
        profile.email = ChatProfile.text(info["email"] as? String) ?? profile.email
        profile.address = ChatProfile.text(info["address"] as? String) ?? profile.address
        let categories = (info["categories"] as? [[String: Any]] ?? []).compactMap { ChatProfile.text($0["name"] as? String) }
        if !categories.isEmpty { profile.category = categories.joined(separator: ", ") }
        if let sites = info["websites"] as? [String], let site = sites.compactMap(ChatProfile.text).first { profile.website = site }
        return profile
    }

    /// `GET /user/my/groups` → `results: {data: [{JID, Name, LinkedParentJID, …}]}` (whatsmeow's GroupInfo). A
    /// community's announcement group without a name of its own takes its community's.
    static func groupNames(_ data: Data) -> [String: String] {
        guard let r = results(data) as? [String: Any], let list = r["data"] as? [[String: Any]] else { return [:] }
        // whatsmeow writes its own field names; a gateway that renames them writes them in lower case.
        func field(_ group: [String: Any], _ key: String) -> String? { nonEmpty(group[key]) ?? nonEmpty(group[key.lowercased()]) }
        var names: [String: String] = [:]
        for group in list {
            if let jid = field(group, "JID"), let name = field(group, "Name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                names[WAJID.normalized(jid)] = name
            }
        }
        for group in list {
            guard let jid = field(group, "JID").map(WAJID.normalized), names[jid] == nil,
                  let parent = field(group, "LinkedParentJID").map(WAJID.normalized), let name = names[parent] else { continue }
            names[jid] = name
        }
        return names
    }

    /// `GET /user/my/groups` → every group you are in, by JID (normalized); nil when the answer holds no list.
    static func joinedGroups(_ data: Data) -> Set<String>? {
        guard let r = results(data) as? [String: Any], let list = r["data"] as? [[String: Any]] else { return nil }
        return Set(list.compactMap { group in (nonEmpty(group["JID"]) ?? nonEmpty(group["jid"])).map(WAJID.normalized) })
    }

    /// `GET /group/info` → `results: {JID, Name, LinkedParentJID, …}` (whatsmeow's GroupInfo), or the same under
    /// `results.data` in newer versions. The group's own name, and the community it belongs to (whose name a group
    /// without one of its own takes).
    static func groupInfo(_ data: Data) -> (name: String?, parent: String?) {
        guard var info = results(data) as? [String: Any] else { return (nil, nil) }
        if let inner = info["data"] as? [String: Any] { info = inner }
        func field(_ key: String) -> String? { nonEmpty(info[key]) ?? nonEmpty(info[key.lowercased()]) }
        let name = (field("Name") ?? nonEmpty((info["GroupName"] as? [String: Any])?["Name"]))?
            .trimmingCharacters(in: .whitespaces)
        return (name?.isEmpty == false ? name : nil, field("LinkedParentJID").map(WAJID.normalized))
    }

    /// The most messages GOWA hands out at once.
    static let messagePage = 100

    /// How many entries a page of `GET /chat/{jid}/messages` held, votes included: what the next page's offset moves by.
    static func messageCount(_ data: Data) -> Int {
        (((results(data) as? [String: Any])?["data"] as? [Any]) ?? []).count
    }

    /// `GET /chat/{jid}/messages` → `results: {data: [{id, chat_jid, sender_jid, sender_display_name,
    /// content, timestamp, is_from_me, media_type, filename}], chat_info}`. Newest first there.
    static func messages(_ data: Data, me: String?) -> [WAMessage] {
        guard let r = results(data) as? [String: Any], let list = r["data"] as? [[String: Any]] else { return [] }
        let chatName = nonEmpty((r["chat_info"] as? [String: Any])?["name"])
        return list.compactMap { m in
            guard let id = m["id"] as? String, let chat = m["chat_jid"] as? String else { return nil }
            let text = (m["content"] as? String) ?? ""
            // A vote kept in the history names no poll: it cannot move one, and is no message either.
            if WAPollData.isVoteText(text) { return nil }
            var msg = WAMessage(
                id: id, chat: chat, sender: (m["sender_jid"] as? String) ?? chat,
                senderName: nonEmpty(m["sender_display_name"]) ?? "",
                text: text, media: gowaStoredMedia(m["media_type"] as? String, filename: nonEmpty(m["filename"])),
                date: ChatJSON.date(m["timestamp"]) ?? .distantPast,
                fromMe: m["is_from_me"] as? Bool ?? false)
            msg.chatName = WAJID.isGroup(chat) ? chatName : nil
            msg.mentionsMe = WAJID.isGroup(chat) && WAMention.textMentions(text, me: me)
            msg.replyTo = repliedTo(m["context_metadata"])
            msg.reactions = ((m["reactions"] as? [[String: Any]]) ?? []).compactMap { r in
                guard let emoji = nonEmpty(r["emoji"]) else { return nil }
                return WAReaction(emoji: emoji, sender: (r["sender_jid"] as? String) ?? "", fromMe: r["is_from_me"] as? Bool ?? false)
            }
            if let poll = WAPollData.gowa(m["poll"]).poll {
                msg.poll = poll
                msg.media = .none
                msg.text = ""
            }
            return msg
        }
    }

    /// `context_metadata` is a JSON string: `{"replied_to_id":"…"}` when the message answers another.
    static func repliedTo(_ metadata: Any?) -> String? {
        guard let text = metadata as? String, let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return nonEmpty(obj["replied_to_id"])
    }

    /// `GET /message/{id}/download` → `results: {filename, file_path, file_url}`. The saved file's path on the
    /// gateway (from `file_url`, else `file_path` under /statics), to fetch from the gateway itself, and its name.
    static func download(_ data: Data) -> (path: String, name: String?)? {
        guard let r = results(data) as? [String: Any] else { return nil }
        let name = nonEmpty(r["filename"])
        if let link = r["file_url"] as? String, let comps = URLComponents(string: link),
           comps.percentEncodedPath.count > 1 {
            return (comps.percentEncodedPath, name)
        }
        if let file = r["file_path"] as? String, file.hasPrefix("statics/"), !file.contains(".."),
           let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            return ("/" + encoded, name)
        }
        return nil
    }

    /// `media_type` of a stored message: image|video|video_note|audio|document|sticker|call or "".
    static func gowaStoredMedia(_ type: String?, filename: String?) -> WAMedia {
        switch type ?? "" {
        case "":                    return .none
        case "image":               return .image
        case "video", "video_note": return .video
        case "audio":               return .voice(seconds: nil)
        case "document":            return .document(name: filename)
        case "sticker":             return .sticker
        default:                    return .other
        }
    }
}

/// GOWA's own releases on GitHub, for "Install WhatsApp" (one click, no Terminal): which zip
/// fits this Mac and the SHA-256 GOWA publishes for it. The release workflow (GoReleaser,
/// .github/workflows/release.yml in GOWA's repo) names them `whatsapp_<version>_darwin_<arch>.zip`
/// (the binary inside is `darwin-<arch>`) next to `checksums-macos.txt`.
enum WAGOWARelease {
    static let latestURL = URL(string: "https://api.github.com/repos/aldinokemal/go-whatsapp-web-multidevice/releases/latest")!

    struct Asset: Equatable, Sendable {
        let name: String
        let url: URL
        let size: Int
        /// "sha256:<hex>" when GitHub gives it.
        let digest: String?
    }

    /// `GET /releases/latest` → `{tag_name, assets: [{name, browser_download_url, size, digest?}]}`.
    static func parse(_ data: Data) -> (version: String, assets: [Asset])? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = obj["tag_name"] as? String, let list = obj["assets"] as? [[String: Any]] else { return nil }
        let assets: [Asset] = list.compactMap { a in
            guard let name = a["name"] as? String, let s = a["browser_download_url"] as? String,
                  let url = URL(string: s) else { return nil }
            return Asset(name: name, url: url, size: (a["size"] as? Int) ?? 0, digest: a["digest"] as? String)
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return (version, assets)
    }

    /// The zip for this Mac ("arm64" or "amd64") and the macOS checksums file.
    static func pick(_ assets: [Asset], arch: String) -> (zip: Asset, checksums: Asset?)? {
        guard let zip = assets.first(where: { $0.name.hasPrefix("whatsapp_") && $0.name.hasSuffix("_darwin_\(arch).zip") }) else { return nil }
        return (zip, assets.first { $0.name == "checksums-macos.txt" })
    }

    /// The binary's name inside the zip.
    static func binaryName(arch: String) -> String { "darwin-\(arch)" }

    /// The SHA-256 (lowercase hex) of `name` in a GoReleaser checksums file ("<hex>  <name>" per line),
    /// else from GitHub's own "sha256:<hex>" digest.
    static func expectedSHA256(for asset: Asset, checksums: String?) -> String? {
        for line in (checksums ?? "").split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 2, parts[1] == Substring(asset.name), parts[0].count == 64 { return parts[0].lowercased() }
        }
        if let d = asset.digest, d.hasPrefix("sha256:"), d.count == 71 { return String(d.dropFirst(7)).lowercased() }
        return nil
    }

    /// "9.2.2" comes before "9.3.0", by number ("9.10" after "9.9"); a leading "v" does not count.
    static func isOlder(_ version: String, than other: String) -> Bool {
        func numbers(_ text: String) -> [Int] {
            (text.hasPrefix("v") ? String(text.dropFirst()) : text).split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let a = numbers(version), b = numbers(other)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x < y }
        }
        return false
    }

    /// Only GitHub serves the download (its assets redirect to githubusercontent.com).
    static func allowedHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return h == "github.com" || h == "api.github.com" || h.hasSuffix(".githubusercontent.com")
    }
}

enum WAOpenWA {
    /// The webhook events Nook asks OpenWA for: messages and their ticks (a failed send among them), emoji, who is
    /// typing, a message edited or deleted for everyone, and the group's changes. `webhookEventsBefore` is asked for
    /// instead when OpenWA refuses one of those names (an older version).
    static let webhookEvents = ["message.received", "message.sent", "message.ack", "message.receipt", "message.failed",
                                "message.edited", "message.revoked", "message.reaction", "presence.update",
                                "group.join", "group.leave", "group.update"]
    static let webhookEventsBefore = ["message.received", "message.sent", "message.ack", "message.receipt",
                                      "message.reaction", "presence.update", "group.join", "group.leave", "group.update"]

    /// `GET /contacts/{id}` → `{name, pushName, number, isMyContact, isBlocked}`: the name they gave themselves and
    /// whether you blocked them.
    static func person(_ obj: [String: Any]) -> ChatProfile {
        var profile = ChatProfile()
        profile.ownName = ChatProfile.text(obj["pushName"] as? String)
        profile.blocked = obj["isBlocked"] as? Bool
        return profile
    }

    /// `GET /groups/{id}` → `{description, owner, createdAt (epoch s), isAnnounce, isReadOnly, participants}`: what it
    /// says of the group besides its people.
    static func groupProfile(_ obj: [String: Any]) -> WAGroupProfile {
        WAGroupProfile(about: ChatProfile.text(obj["description"] as? String), created: ChatJSON.epoch(seconds: obj["createdAt"]),
                       createdBy: nonEmpty(obj["owner"]), adminsOnly: obj["isAnnounce"] as? Bool, locked: obj["isReadOnly"] as? Bool)
    }

    /// A session: `{id (uuid), name, status, phone, pushName, …}`.
    /// status: created|initializing|qr_ready|authenticating|ready|disconnected|action_required|failed.
    static func session(_ obj: Any?) -> (id: String, status: String, phone: String?)? {
        guard let s = obj as? [String: Any], let id = s["id"] as? String, !id.isEmpty else { return nil }
        return (id, (s["status"] as? String) ?? "", nonEmpty(s["phone"]))
    }

    /// `GET /api/sessions?name=…` → a bare array of sessions.
    static func firstSession(_ data: Data) -> (id: String, status: String, phone: String?)? {
        let json = try? JSONSerialization.jsonObject(with: data)
        if let list = json as? [Any] { return list.lazy.compactMap(session).first }
        return session(json)
    }

    static func status(_ s: (id: String, status: String, phone: String?)) -> WAStatus {
        switch s.status {
        case "ready":                 return WAStatus(link: .connected, me: s.phone)
        case "qr_ready":              return WAStatus(link: .needsQR, me: nil)
        default:                      return WAStatus(link: .connecting, me: s.phone)
        }
    }

    /// Sessions that must be started before a QR can come: never started, stopped or failed.
    static func needsStart(_ status: String) -> Bool {
        ["created", "disconnected", "failed"].contains(status)
    }

    /// `GET /api/sessions/{id}/qr` → `{qrCode: "data:image/png;base64,…", status}`: the PNG bytes.
    static func qrPNG(_ data: Data) -> Data? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let url = obj["qrCode"] as? String,
              let comma = url.firstIndex(of: ","), url.hasPrefix("data:image/png;base64") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
    }

    /// `GET /api/sessions/{id}/chats` → bare `[{id, name, isGroup, unreadCount, timestamp, …}]`.
    static func chats(_ data: Data) -> [(jid: String, name: String, unread: Int, last: Date)] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { c in
            guard let id = c["id"] as? String, !id.isEmpty else { return nil }
            return (id, (c["name"] as? String) ?? "", (c["unreadCount"] as? Int) ?? 0, ChatJSON.epoch(seconds: c["timestamp"]) ?? .distantPast)
        }
    }

    /// The same list's `pinned` flags, by the chat's id as OpenWA gives it: only the chats that carry one.
    static func pinned(_ data: Data) -> [String: Bool] { flags("pinned", data) }

    /// The same list's `muted` flags, as `pinned`.
    static func muted(_ data: Data) -> [String: Bool] { flags("muted", data) }

    private static func flags(_ field: String, _ data: Data) -> [String: Bool] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [:] }
        var out: [String: Bool] = [:]
        for c in list {
            guard let id = c["id"] as? String, !id.isEmpty, let flag = c[field] as? Bool else { continue }
            out[id] = flag
        }
        return out
    }

    /// `GET /api/sessions/{id}/messages` → `{messages: [{waMessageId, chatId, from, author, chatName,
    /// body, type, direction, timestamp (s), metadata}], total}`.
    static func messages(_ data: Data, me: String?) -> [WAMessage] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = obj["messages"] as? [[String: Any]] else { return [] }
        return list.compactMap { m in
            guard let id = nonEmpty(m["waMessageId"]) ?? nonEmpty(m["id"]),
                  let chat = m["chatId"] as? String, !chat.isEmpty else { return nil }
            let type = (m["type"] as? String) ?? "text"
            let metadata = m["metadata"] as? [String: Any]
            let media = metadata?["media"] as? [String: Any]
            var msg = WAMessage(
                id: id, chat: chat, sender: nonEmpty(m["author"]) ?? (m["from"] as? String) ?? chat,
                senderName: "", text: (m["body"] as? String) ?? "",
                media: WAWebhook.openwaMedia(type, filename: nonEmpty(media?["filename"]),
                                             gif: WAWebhook.isGIF(m) || WAWebhook.isGIF(media)),
                date: ChatJSON.epoch(seconds: m["timestamp"]) ?? .distantPast,
                fromMe: m["direction"] as? String == "outgoing")
            msg.chatName = nonEmpty(m["chatName"])
            if msg.fromMe { msg.receipt = (m["status"] as? String).flatMap(WAReceipt.init(status:)) }
            if WAJID.isGroup(chat), let me { msg.mentionsMe = WAMention.textMentions(msg.text, me: me) }
            let quoted = metadata?["quotedMessage"] as? [String: Any]
            msg.replyTo = nonEmpty(quoted?["id"])
            msg.quotedText = nonEmpty(quoted?["body"])
            if let poll = WAPollData.openwa(metadata?["poll"] ?? m["poll"]) {
                msg.poll = poll
                msg.media = .none
                msg.text = ""
            }
            // Deleted for everyone: it keeps its place, with nothing of what it said.
            return type == "revoked" ? msg.withdrawn() : msg
        }
    }

    /// NestJS error: `{statusCode, message (string or [string]), error}`.
    static func errorMessage(_ data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let s = obj["message"] as? String { return s }
        return (obj["message"] as? [String])?.joined(separator: ", ")
    }
}

// MARK: - Helpers

enum WAMention {
    /// "@33612345678" in the text, for this account's number (how GOWA shows a mention of you).
    static func textMentions(_ text: String, me: String?) -> Bool {
        guard let me, case let digits = WAJID.digits(me), digits.count >= ChatHandle.digitCount.lowerBound else { return false }
        return text.contains("@" + digits)
    }
}

extension WAJID {
    /// The user part's digits: "33612345678:3@s.whatsapp.net" → "33612345678" (`ChatHandle.digits`).
    static func digits(_ jid: String) -> String { ChatHandle.digits(jid) }

    /// Two ids of the same person, whatever their server part (@c.us, @s.whatsapp.net, a bare number).
    static func sameUser(_ a: String, _ b: String) -> Bool {
        let x = digits(a), y = digits(b)
        return !x.isEmpty && x == y
    }

    /// The same person reacting: their number, else (an @lid) the id itself.
    static func sameReactor(_ a: String, _ b: String) -> Bool {
        sameUser(a, b) || a == b
    }
}

/// A group's members as a gateway lists them, whatever its field names: whatsmeow's (`JID`, `PhoneNumber`, `LID`,
/// `DisplayName`), OpenWA's (`id`, `name`, `pushname`), others' (`id`, `fullName`, `isSelf`), or bare ids.
enum WAMembers {
    static func list(_ value: Any?) -> [WAMember] {
        let items = (value as? [Any]) ?? (((value as? [String: Any])?["items"]) as? [Any]) ?? []
        return items.compactMap { item in
            if let id = item as? String, !id.isEmpty { return WAMember(ids: [id], name: "") }
            guard let p = item as? [String: Any], p["isSelf"] as? Bool != true else { return nil }
            func field(_ key: String) -> String? {
                nonEmpty(p[key]) ?? nonEmpty(p[key.prefix(1).lowercased() + String(key.dropFirst())]) ?? nonEmpty(p[key.lowercased()])
            }
            // OpenWA can give the id as an object: {_serialized: "316…@c.us"}.
            let serialized = nonEmpty((p["id"] as? [String: Any])?["_serialized"])
            let ids = [field("JID"), field("PhoneNumber"), field("LID"), field("Id"), serialized].compactMap { $0 }
            guard !ids.isEmpty else { return nil }
            let name = field("DisplayName") ?? field("FullName") ?? field("Name") ?? field("Pushname") ?? field("PushName") ?? ""
            // whatsmeow's `IsAdmin`/`IsSuperAdmin`, OpenWA's `isAdmin`/`isSuperAdmin`, Baileys' `admin: "admin"|"superadmin"`.
            let admin = ["IsAdmin", "IsSuperAdmin", "isAdmin", "isSuperAdmin"].contains { p[$0] as? Bool == true }
                || ["admin", "superadmin"].contains((p["admin"] as? String) ?? "")
            return WAMember(ids: ids, name: name.trimmingCharacters(in: .whitespaces), admin: admin)
        }
    }

    /// The members without you: `me` is your number or JID, `selves` the user ids a network gives you.
    static func others(_ members: [WAMember], me: String?, selves: [String] = []) -> [WAMember] {
        members.filter { member in
            !(me.map(member.matches) ?? false) && !selves.contains { member.ids.contains($0) }
        }
    }
}

private func nonEmpty(_ v: Any?) -> String? {
    guard let s = v as? String, !s.isEmpty else { return nil }
    return s
}

// MARK: - Text for the brain

/// Pure helpers: who a recipient means, and messages as text. Tested in WhatsAppTests.
enum WhatsAppRecipients {
    /// A chat by id or number, else by name: exact, then the first name or a word of it, then a part of it, then a
    /// typo, as every app's chats are found (`ChatRecipients.pick`). Nil when nothing matches or two different chats
    /// match equally well.
    static func match(_ wanted: String, in chats: [(jid: String, name: String)]) -> (jid: String, name: String)? {
        ChatRecipients.pick(wanted, in: chats, id: { WAJID.normalized($0.jid) }, name: \.name, number: \.jid,
                            isID: { asked, chat in asked.contains("@") && WAJID.normalized(chat.jid) == WAJID.normalized(asked) }).found
    }

    /// What stands for a message's file in the text: every app's placeholder (`ChatMedia.placeholder`), and WhatsApp's
    /// own for what is no file.
    static func label(_ media: WAMedia) -> String? {
        switch media {
        case .none: return nil
        case .location: return "[location]"
        case .contact: return "[contact]"
        case .other: return "[attachment]"
        case .image, .video, .gif, .audio, .voice, .document, .sticker: return media.chatMedia()?.placeholder
        }
    }

    /// One line per message: "2026-10-18 14:02 Lisa: text".
    static func lines(_ messages: [WAMessage], chatName: String, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return messages.sorted { $0.date < $1.date }.map { message in
            let who = message.fromMe ? "Me" : (message.senderName.isEmpty ? chatName : message.senderName)
            let poll = message.poll.map { poll in
                "[poll] \(poll.question): " + poll.chatPoll.options.map { "\($0.text) (\($0.votes))" }.joined(separator: ", ")
            }
            let text = [label(message.media), poll, message.text.isEmpty ? nil : message.text].compactMap { $0 }.joined(separator: " ")
            return "\(format.string(from: message.date)) \(who): \(text)"
        }.joined(separator: "\n")
    }

    /// The conversations with something new, for the brain's context and the overview tool.
    static func overview(_ conversations: [WAConversation], limit: Int = 12) -> String {
        conversations.prefix(limit).map { conversation in
            let last = conversation.messages.last
            let preview = last.map { message in
                (message.fromMe ? "Me: " : "") + ([label(message.media), message.text.isEmpty ? nil : String(message.text.prefix(120))]
                    .compactMap { $0 }.joined(separator: " "))
            } ?? ""
            let unread = conversation.unread > 0 ? " (\(conversation.unread) unread)" : ""
            return "- \(conversation.name)\(conversation.isGroup ? " [group]" : "")\(unread): \(preview)"
        }.joined(separator: "\n")
    }
}

// MARK: - HMAC-SHA256

func waHMACSHA256(key: Data, message: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
}

/// Which of the groups the phone knows you left: the ones missing from the list of groups you are in. A list that holds
/// none of the known groups is no answer (a gateway that failed quietly): nil keeps what was known.
enum WhatsAppLeftGroups {
    static func left(known: [String], joined: Set<String>) -> Set<String>? {
        let groups = Set(known.map(WAJID.normalized).filter(WAJID.isGroup))
        guard !groups.isEmpty else { return [] }
        guard !groups.isDisjoint(with: joined) else { return nil }
        return groups.subtracting(joined)
    }
}
