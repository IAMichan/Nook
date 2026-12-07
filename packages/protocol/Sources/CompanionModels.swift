import Foundation

// Nook Companion: the iPhone app that shows which sessions need you, and lets you approve, answer, send and stop.
// This file is shared by the Mac app and the iPhone app and depends on Foundation only, so its rules are tested on Linux.
//
// Security model (docs/COMPANION.md):
// - A device pairs once with a 32-byte key that the Mac shows as a code (QR or text) while a pairing window of five minutes
//   is open. The key never travels over the network again.
// - Every message is sealed (ChaCha20-Poly1305, see CompanionSeal) with a key derived from it, so the network sees neither
//   session titles nor commands, and a message cannot be changed or forged.
// - A request carries a timestamp and a unique id; the Mac refuses old ones and repeats (RequestGuard).
// - The phone may approve only what is low risk (CompanionPolicy); anything else it can deny or leave for the Mac.

enum CompanionConstants {
    static let bonjourType = "_nookcompanion._tcp"
    static let linkScheme = "nook"
    static let linkHost = "pair"
    /// The host of a code that pairs another computer as a machine to run sessions on (`nook://machine?…`, see
    /// `MachineDigest`), so a phone never takes one for its own pairing code.
    static let machineLinkHost = "machine"
    static let maxFrame = 256 * 1024
    /// How far a request's clock may differ from the Mac's.
    static let freshness: TimeInterval = 60
    static let pairingWindow: TimeInterval = 300
    static let excerptLimit = 600
    /// One line of a conversation (a session's timeline or a Nook chat) as the phone sees it.
    static let lineLimit = 4_000
    /// What the lines of one answer may take together, well under `maxFrame` once sealed and framed.
    static let linesBudget = 150_000
}

/// What the Mac shows to pair: where to connect and the key. `nook://pair?h=<host>&p=<port>&k=<base64url key>&n=<name>`,
/// followed by `&a=<address>` for every other address the Mac can be reached at now (its LAN and Tailscale addresses).
struct PairingLink: Equatable, Sendable {
    var host: String
    var port: UInt16
    var key: Data
    var macName: String
    /// Other addresses to try (`CompanionRoutes.initial`); a phone that does not know them reads only `h`.
    var alternates: [String] = []
    /// The relay the Mac keeps a connection to (`CompanionRelay`, `&r=<https address>`), to reach it from anywhere.
    var relay: String?
    /// A machine code (`nook://machine`): another computer pairs with it to run its sessions there over SSH, not a phone.
    var machine = false

    /// Most alternate addresses a code carries, so the QR code stays easy to scan.
    static let maxAlternates = 6

    static let keyLength = 32

    var url: URL? {
        var c = URLComponents()
        c.scheme = CompanionConstants.linkScheme
        c.host = machine ? CompanionConstants.machineLinkHost : CompanionConstants.linkHost
        c.queryItems = [URLQueryItem(name: "h", value: host), URLQueryItem(name: "p", value: String(port)),
                        URLQueryItem(name: "k", value: Base64URL.encode(key)), URLQueryItem(name: "n", value: macName)]
            + alternates.prefix(Self.maxAlternates).map { URLQueryItem(name: "a", value: $0) }
            + (relay.map { [URLQueryItem(name: "r", value: $0)] } ?? [])
        return c.url
    }

    static func parse(_ text: String) -> PairingLink? {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == CompanionConstants.linkScheme,
              c.host == CompanionConstants.linkHost || c.host == CompanionConstants.machineLinkHost else { return nil }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] where q[item.name] == nil { q[item.name] = item.value ?? "" }
        guard let host = q["h"], validHost(host), let portText = q["p"], let port = UInt16(portText), port > 0,
              let keyText = q["k"], let key = Base64URL.decode(keyText), key.count == keyLength else { return nil }
        let name = String((q["n"] ?? "Mac").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(60))
        var seen: Set<String> = [host.lowercased()]
        let alternates = (c.queryItems ?? []).filter { $0.name == "a" }.compactMap(\.value)
            .filter { validHost($0) && seen.insert($0.lowercased()).inserted }
        return PairingLink(host: host, port: port, key: key, macName: name.isEmpty ? "Mac" : name,
                           alternates: Array(alternates.prefix(maxAlternates)), relay: q["r"].flatMap(CompanionRelay.normalize),
                           machine: c.host == CompanionConstants.machineLinkHost)
    }

    /// An IPv4/IPv6 address or a host name; nothing with a scheme, path, credentials or spaces.
    static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 253 && host.allSatisfy { $0.isLetter || $0.isNumber || "-._:".contains($0) }
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

// MARK: Messages

enum CompanionOp: String, Codable, Sendable, CaseIterable {
    /// `decide`: `allow` answers the request `item` of `session`; with a denial `text` is the reason the agent is told.
    case hello, list, decide, answer, send, stop
    /// The phone's APNs token (`text`, hex) and its environment (`item`: "production" or "development"); `unregister` removes it.
    case register, unregister
    /// What a new session can start with (`launch` in the answer); `start` starts one (`launch` in the request).
    case options, start
    /// The recent conversation of one session (`session`). With `CompanionFeature.fullTranscript`, `item` may name the
    /// oldest entry the phone has: the answer then holds the page before it (`timelineBefore`), empty at the start.
    case timeline
    /// The session the phone has open (`session`; nil when it closed it): its conversation follows by itself over the
    /// subscribed connection, as changes after the entry the phone has (`CompanionResponse.timelineAfter`), instead of
    /// the phone asking every few seconds (`CompanionFeature.liveTimeline`). With `CompanionFeature.resume`, `item` may
    /// name the last entry the phone already has (from its cache), and the answer holds only what came after it.
    case watch
    /// What a session changed in its folder (`session`): every changed file with its lines and its patch
    /// (`CompanionResponse.diff`, `CompanionFeature.diff`).
    case diff
    /// A session's terminals with their last lines (`terminals` in the answer), and one folder or file of its folder (`item`:
    /// the path in it; `folder` in the answer). See `CompanionWorkspace`.
    case terminals, files
    /// Nook's own chats: the list, one conversation (`conversation`), a question (`text`; a new conversation when
    /// `conversation` is nil) and stopping the answer that is being written.
    case chats, chat, ask, chatStop
    /// Nook's home: what waits, the agenda, what plays, the limits and where to start (`home` in the answer).
    case home
    /// Plan limits and what the sessions used over a range (`item`: "today", "week" or "month"; `usage` in the answer).
    case usage
    /// Play/pause, next or previous track (`text`: "playpause", "next", "previous"); answered with `home`.
    case music
    /// The Chats tab: every chat app in one inbox (`inbox` in the answer); one chat's messages (`item`: the chat's id,
    /// `inboxLines` in the answer); your own words to a chat that can be answered from Nook (`item`, `text`, and
    /// `replyTo` when it answers one of its messages); and read or unread by hand (`item`, `allow`: true is read).
    case inbox, inboxChat, inboxSend, inboxMark
    /// The chat the phone has open in the Chats tab (`item`; nil when it closed it): its messages follow by themselves over
    /// the subscribed connection (`CompanionResponse.inboxChat`), instead of the phone asking every few seconds
    /// (`CompanionFeature.liveChats`). Answered like `inboxChat`.
    case watchChat
    /// Nook's conversation the phone has open (`conversation`; nil when it closed it): its messages follow by themselves
    /// over the subscribed connection while Nook writes (`CompanionResponse.messagesConversation`), instead of the phone
    /// asking every second or two (`CompanionFeature.liveConversation`). Answered like `chat`.
    case watchConversation
    /// The pictures of chats (`items`: chat ids, at most `ChatAvatar.batch`), small enough to travel in one answer
    /// (`CompanionResponse.avatars`, `CompanionFeature.avatars`).
    case avatars
    /// Live Activities: the phone's push-to-start token, an activity's update token, an ended activity, or the switch
    /// turned off (`live`).
    case liveActivity
    /// Manages a session from the phone (`session`; `item` is one of `SessionAction`, `text` the new name of `rename`).
    case manage
    /// Keeps the connection open: the Mac answers like `list`, then sends the sessions again whenever they change, as
    /// answers with this request's id and a growing `seq`. Other requests can travel over the same connection.
    case subscribe
    /// A cheap sign of life on an open connection, and a quick check whether a route reaches the Mac.
    case ping
    /// Opens Nook's update panel on the Mac (`CompanionFeature.requestUpdate`), so the update waits there for a click.
    /// It never installs anything; `message` in the answer is "available", "none" or "unavailable".
    case requestUpdate
    /// Installs the update `HomeDigest.update` offers, or restarts into one that waits for working agents
    /// (`CompanionFeature.installUpdate`). `message` in the answer: "installing", "waiting" (agents still work; send it
    /// again to restart now), "restarting", "none", "blocked" (the checkout needs the Mac) or "unavailable"; `home`
    /// comes along.
    case installUpdate
    /// Pull requests (`CompanionFeature.pullRequests`): the Mac's list, or a session's linked ones with `session` (`pulls`
    /// in the answer); one pull request in full by its address (`item`; `pull` in the answer); an action on it
    /// (`item`, `pullAction`); and a new session that works on it (`pullWork`; `created` in the answer).
    case pulls, pull, pullAct, pullWork
    /// The Mac's issues from every forge and tracker it reads (`CompanionFeature.issues`; `issues` in the answer).
    case issues
    /// Older sessions than the live list holds, a page at a time, and older sessions that match words
    /// (`CompanionFeature.history`): `text` is the words (nil or empty pages through all of them), `item` the cursor
    /// from the last page's `CompanionResponse.cursor` (nil: from the start). `sessions` in the answer, and `cursor`
    /// while there are more.
    case history
    /// A piece of one file of a session's folder (`CompanionFeature.filePreview`), to preview on the phone: `item` is
    /// its path as for `files`, `text` the byte offset to read from ("0" or nil for the start). `fileChunk` in the answer.
    case fileData
    /// One entry of a session's conversation in full (`session`, `item`: the entry's id), for an entry the timeline
    /// clipped (`TimelineEntry.clipped`); `entryText` in the answer (`CompanionFeature.fullTranscript`).
    case entry
    /// The phone's own device key (`CompanionDeviceKey`, `CompanionFeature.deviceKey`): `text` is its public half (X9.63,
    /// base64). The Mac keeps the first one it gets for a pairing; `message` in the answer is "bound", or "other" when it
    /// already holds a different one (the phone has to pair again).
    case bindKey
    /// The Chats tab as on the Mac (`CompanionFeature.chatActions`, `CompanionChats.swift`): an action in a chat (`item`,
    /// `chatAction`; answered like `inboxChat`, with `inbox`), older messages of a chat (`item`, `text` the oldest message
    /// the phone has; `inboxLines` with `inboxBefore`), the photos of messages (`item`, `items` the messages, at most
    /// `InboxMedia.batch`; `inboxMedia`), a chat's info (`item`; `inboxInfo`), and the chats whose name, people or
    /// messages hold words (`text`; `inboxFound`, the matching message as each one's preview). With `chatActions`, `inbox`
    /// with `allow` true also lists status updates and channels (`InboxChatDigest.kind`), as the Mac's per-app tabs do.
    case inboxAct, inboxOlder, inboxMedia, inboxInfo, inboxSearch
    /// The Mac's notification settings for its phones (`CompanionFeature.notifySettings`, `CompanionNotifySettings`):
    /// read them (`notify` in the answer), and change them (`notify` in the request; the new ones in the answer).
    case notifySettings, notifySet
    /// Nook's conversations as on the Mac's Nook tab (`CompanionFeature.nookChats`, `CompanionNookChats.swift`): an action
    /// on one (`conversation`, `nookAction`; answered with `conversations`, and `messages` after `retry`), and the
    /// conversations whose title or last answer hold words (`text`, empty for all; `allow` true searches the archive
    /// instead; `conversationsFound` in the answer).
    case chatAct, chatSearch
    /// The choices of Nook's composer (`CompanionFeature.nookComposer`, `CompanionNookComposer.swift`): read them
    /// (`nookComposer` in the answer, for `conversation` when one is open), and change one (`text` the kind, `item` the
    /// choice, `allow` on or off; the new ones in the answer).
    case nookComposer, nookComposerSet
    /// What Nook could do next (`CompanionFeature.actionSuggestions`, `CompanionSuggestions.swift`): run the steps on
    /// offer for a conversation, or put them away (`item` its key, `text` a `SuggestionAct`).
    case suggestionAct
    /// The Mac's one git step for a session (`CompanionFeature.gitQuick`, `CompanionGit.swift`): what its branch needs
    /// (`session`; `gitQuick` in the answer), and starting one of those steps (`item` the step, `allow` true confirms a
    /// push to the default branch; `gitQuick` in the answer with the step under way).
    case git, gitAct
    /// Scheduled tasks (`CompanionFeature.scheduledTasks`, `CompanionTasks.swift`): the list (`tasks` in the answer), and
    /// running, pausing, resuming or deleting one (`item` its id, `text` a `ScheduledTaskAct`; the list in the answer).
    case tasks, taskAct
    /// Another computer paired with a machine code (`PairingLink.machine`) asks whether its sessions can run here over
    /// SSH: `text` is its SSH public key, which this computer lets log in. `machine` in the answer. Only a computer paired
    /// as a machine gets an answer; Nook on Windows and Linux answers it (the Mac does not yet).
    /// `tunnel`: the same machine turns this connection into a tunnel to the SSH server here. After the answer the bytes
    /// on the connection are SSH's own (encrypted and authenticated by SSH), both ways, until either side closes.
    case machine, tunnel
    /// A session's local dev servers (`session`; `servers` in the answer), and one request to one of them, answered by
    /// the server on the computer's loopback address (`preview` in the request and the answer; `CompanionPreview.swift`,
    /// `CompanionFeature.preview`).
    case servers, preview
    /// Confirms or cancels a Nook chat message's proposed action plan or mail draft (`CompanionFeature.actionCards`):
    /// `conversation` is the Nook chat id, `item` is the message id (for a plan) or mail draft id (for a mail), and
    /// `text` is one of `ChatConfirmAction` ("planRun", "planCancel", "mailSend", "mailDismiss", "mailOpen").
    case chatConfirm
}

/// What `CompanionOp.chatConfirm` does to a proposed plan or mail draft in a Nook chat.
enum ChatConfirmAction: String, Codable, Sendable, CaseIterable {
    case planRun, planCancel, mailSend, mailDismiss, mailOpen
}

/// What the phone may do to a session besides answering it, as the Mac's Agents list offers it. The Mac lists the ones
/// that apply in `SessionDigest.actions`.
enum SessionAction: String, Codable, Sendable, CaseIterable {
    case rename, archive, snoozeHour, snoozeEvening, snoozeTomorrow, unsnooze
    /// Snoozed until a moment you pick (`text`: seconds since 1970; `CompanionSnooze`), and until the usage limit that
    /// stopped the session resets (`SessionDigest.limitResetsAt`).
    case snoozeUntil, snoozeLimitReset
    /// Snoozed without a time, until the session needs you again: a question, an approval, or a turn that ends
    /// (`SnoozePolicy.untilNeeded` on the Mac). The digest's `snoozedUntil` is then a moment far ahead. An older phone
    /// leaves it out, like any action it does not know.
    case snoozeUntilNeeded
    /// Ends the process of an agent outside Nook; it saves its conversation, so it can be continued in Nook.
    case end
    /// "Main thread" on or off: the agent hands its work to sub-threads that report back (`MainThread` on the Mac). The
    /// Mac lists the one that applies, only for an agent that may delegate.
    case mainThreadOn, mainThreadOff
    /// The Agents list's row and header menus as on the Mac (`CompanionFeature.agentsTab`, `CompanionSessions.swift`):
    /// pinned on top, settled away or back, marked unread, forked into a new session (the fork's id in `created`), the
    /// last task again, the agent's process restarted, a new title written, and deleted (with its own worktree when no
    /// other session uses it and Git can remove it cleanly).
    case pin, unpin, settle, reopen, markUnread, fork, retry, restartAgent, regenerateTitle, delete, deleteWithWorktree
    /// Seen without opening it, as the Mac's "Mark as read": a session done since you last looked (`attention` "ready")
    /// stops reading as done. The Mac lists it instead of `markUnread` while the session reads as done.
    case markRead
    /// The composer's choices for the next turns (`SessionDigest.controls`): `text` is the reasoning effort ("" for the
    /// agent's default), the mode ("agent" or "plan"), or the model id. And a message waiting in line taken out (`text` its
    /// id, `SessionDigest.queued`).
    case setEffort, setMode, setModel, unqueue
    /// The access of the next turns (`SessionControls.accesses`): `text` is a `PermissionPolicy` raw value, capped at
    /// "allow edits" unless the phone has `CompanionScope.fullControl`. Listed only while the session is not in Plan.
    case setAccess
    /// A message waiting in line, as the Mac's queue tray handles it: its words changed (`items` its id, `text` the new
    /// words), moved to another place in the line (`items` its id, `text` the place from 0), or sent now, ahead of the rest
    /// (`items` its id: it steers a running turn, or starts the next one, as the tray's arrow does). The Mac lists each
    /// only while it applies; a phone from before them leaves the names out.
    case editQueued, moveQueued, sendQueuedNow
    /// Runs the session on another model from its next turn, as the model menu of the Mac's composer: `text` is one of
    /// the agent's `LaunchOptions.Agent.models` ids ("" for the agent's own default). The agent and account stay.
    case model
}

/// What a Mac can do beyond the first version of the protocol. The phone only offers what the Mac lists, so a phone that
/// is newer than its Mac never sends a request the Mac cannot read.
enum CompanionFeature {
    static let start = "start"
    static let timeline = "timeline"
    static let chat = "chat"
    static let home = "home"
    static let usage = "usage"
    static let music = "music"
    static let inbox = "inbox"
    /// The Mac takes `liveActivity` requests and sends Live Activity pushes.
    static let liveActivity = "liveActivity"
    /// The Mac can deliver Live Activity pushes through the relay without a personal APNs key.
    static let liveRelayActivity = "liveRelayActivity"
    /// The Mac takes `manage` requests and lists `SessionDigest.actions`; terminal sessions come with their transcript.
    static let manage = "manage"
    /// The Mac takes `subscribe` and `ping`, and keeps a subscribed connection open.
    static let stream = "stream"
    /// The Mac reports where it can be reached (`CompanionResponse.endpoints`).
    static let routes = "routes"
    /// The Mac answers a repeated request that changed something with its first answer (`CommandReceipts`), so the
    /// phone may send it again after a lost answer, and keep messages in an outbox while the Mac is away.
    static let retry = "retry"
    /// The Mac says which relay it uses (`CompanionResponse.relay`) and answers phones that come through it.
    static let relay = "relay"
    /// The Mac takes `requestUpdate`: it opens its update panel when the phone asks.
    static let requestUpdate = "requestUpdate"
    /// The Mac takes `installUpdate` and says in `HomeDigest.update` when there is one.
    static let installUpdate = "installUpdate"
    /// A message to a working session can steer its turn instead of waiting for it (`CompanionRequest.steer`).
    static let steer = "steer"
    /// The Mac takes `watch` and sends the open session's conversation as it changes (`TimelineDelta`).
    static let liveTimeline = "liveTimeline"
    /// The Mac sends incremental session list diffs (`sessionsChanged`/`sessionsRemoved`) and streaming timeline appends
    /// (`timelineAppend`) over subscribed connections.
    static let sessionDeltas = "sessionDeltas"
    /// The Mac answers `diff` with a session's changed files.
    static let diff = "diff"
    /// The Mac answers `terminals` and `files`.
    static let workspace = "workspace"
    /// The Mac takes pictures with `send` and `start` (`CompanionRequest.images`).
    static let images = "images"
    /// The Mac says its own time with a `stale` refusal (`CompanionResponse.macTime`), so the phone can correct for a clock
    /// that is off (`CompanionClock`).
    static let clock = "clock"
    /// The Mac tells a phone it removes, over its live connection, before it forgets its key (`CompanionResponse.revoked`).
    static let revoke = "revoke"
    /// The Mac takes `foreground` with `subscribe` and `ping`, and leaves out pushes for a phone that is connected live
    /// and in front (`ForegroundPolicy`).
    static let foreground = "foreground"
    /// `watch` may name the last entry the phone has (`item`): the Mac answers with only what came after
    /// (`TimelineDelta.resume`).
    static let resume = "resume"
    /// The Mac answers `pulls`, `pull`, `pullAct` and `pullWork`.
    static let pullRequests = "pullRequests"
    /// The Mac takes files with `send` and `start` (`CompanionRequest.attachments`), as from the share sheet.
    static let attachments = "attachments"
    /// The Mac answers `history`: older sessions a page at a time, and a search through all of them.
    static let history = "history"
    /// The Mac opens compressed requests and compresses large answers for a phone that asks for it
    /// (`CompanionRequest.compression`, `CompanionWire`).
    static let compression = "compression"
    /// The Mac answers `fileData`: any file of a session's folder in pieces, up to `FileChunk.maxFileBytes`.
    static let filePreview = "filePreview"
    /// The Mac sends the Chats tab's list (`inbox`) and Nook's conversations (`conversations`) over the subscribed
    /// connection whenever they change, and takes `watchChat`: the open chat's messages follow by themselves.
    static let liveChats = "liveChats"
    /// The Mac says which picture each chat has (`InboxChatDigest.avatar`) and answers `avatars` with them.
    static let avatars = "avatars"
    /// The Mac answers `entry` with a clipped entry in full, marks clipped entries (`TimelineEntry.clipped`), and pages
    /// back through older entries (`timeline` with `item`).
    static let fullTranscript = "fullTranscript"
    /// The Mac answers `avatars` for "app:<id>" with the chat app's icon (`ChatAvatar.appPrefix`), and lists a chat's
    /// photo from Contacts as its picture when the chat has none of its own.
    static let appIcons = "appIcons"
    /// The Mac takes `watchConversation`: the open Nook conversation's messages follow by themselves, as Nook writes them.
    static let liveConversation = "liveConversation"
    /// The Mac takes `bindKey` and from then on wants the phone's requests signed (`CompanionDeviceKey`).
    static let deviceKey = "deviceKey"
    /// The Chats tab does what the Mac's does (`CompanionChats.swift`): `inboxAct`, `inboxOlder`, `inboxMedia`,
    /// `inboxInfo`, pictures and files with `inboxSend`, every list (chats, status, channels) with `InboxChatDigest.kind`,
    /// and what each chat takes in `InboxChatDigest.abilities`.
    static let chatActions = "chatActions"
    /// The Pull requests page does what the Mac's does (`CompanionPullRequests.swift`): the row's labels, opened time,
    /// comments and checks (`PullDigest`), the Summary's side info, the conversation and threads, and the actions of the
    /// Mac's menu (`PullDetailDigest.actions`, the new `CompanionPullAction.Kind`s).
    static let pullActions = "pullActions"
    /// The Mac answers `issues`: the Issues page's list (`CompanionIssues.swift`).
    static let issues = "issues"
    /// The Mac answers `notifySettings` and takes `notifySet`.
    static let notifySettings = "notifySettings"
    /// The Nook tab does what the Mac's does (`CompanionNookChats.swift`): `chatAct`, `chatSearch`, the list's flags on
    /// `ChatDigest` (pinned, archived, unread, created, scheduled, queued), `conversationsArchived`, a question to a
    /// busy conversation that waits in line instead of stopping the answer, and pictures with `ask`.
    static let nookChats = "nookChats"
    /// `ChatLine` carries interactive `plan` and `mails` cards, and the Mac handles `CompanionOp.chatConfirm`.
    static let actionCards = "actionCards"
    /// Nook's composer has the Mac's model, access and source choices (`CompanionNookComposer.swift`).
    static let nookComposer = "nookComposer"
    /// What Nook could do next shows in a session, a chat with Nook and a chat of your apps (`CompanionSuggestions.swift`).
    static let actionSuggestions = "actionSuggestions"
    /// The Agents tab does what the Mac's does (`CompanionSessions.swift`): more `SessionAction`s, the list's shelves
    /// (`SessionDigest.pinned`, `settled`, `snoozedUntil`), "Always allow" (`CompanionRequest.decision`), several
    /// questions and multi-select (`SessionDigest.Item.questions`, `CompanionRequest.answers`), the composer's effort,
    /// mode and model (`SessionDigest.controls`), the messages in line (`SessionDigest.queued`), and effort, access,
    /// base branch and files for a new session (`LaunchOptions`, `LaunchRequest`).
    static let agentsTab = "agentsTab"
    /// The Mac answers `git` and takes `gitAct`: a session's commit, push and pull request from the phone.
    static let gitQuick = "gitQuick"
    /// The Mac answers `tasks` and takes `taskAct`: its scheduled tasks on the phone.
    static let scheduledTasks = "scheduledTasks"
    /// The Mac answers `servers` and `preview`: a session's dev server opens on the phone (`CompanionPreview.swift`).
    static let preview = "preview"
    /// Opt-in per device (`CompanionScope.fullControl`): allows all tool/command/MCP/browser approvals, full permission
    /// modes, Nook `more` access, plan execution, and mail sending from the phone.
    static let fullControl = "fullControl"
    static let all = [agentsTab, gitQuick, scheduledTasks, preview, workspace, start, timeline, chat, home, usage, music, inbox, liveActivity, liveRelayActivity, manage, stream, routes, retry, relay, requestUpdate, installUpdate,
                      steer, liveTimeline, sessionDeltas, diff, images, clock, revoke, foreground, resume, pullRequests, attachments, history,
                      compression, filePreview, liveChats, avatars, fullTranscript, appIcons, liveConversation, deviceKey, chatActions, nookChats, actionCards, pullActions, notifySettings,
                      nookComposer, actionSuggestions, issues, fullControl]
}

/// A new session, as the phone asks for it. The Mac decides the rest (account, model, permissions) from its own defaults.
struct LaunchRequest: Codable, Equatable, Sendable {
    /// `RunProvider` raw value, one of `LaunchOptions.agents`.
    var agent: String
    /// One of `LaunchOptions.projects`: the phone can only pick a folder the Mac already worked in.
    var project: String
    var task: String
    var title: String?
    var plan: Bool
    var worktree: Bool
    /// One of the agent's `LaunchOptions.Agent.models`; nil keeps the Mac's default for the agent.
    var model: String?
    /// Start as a main thread (`LaunchOptions.Agent.canMainThread`); nil from a phone that does not offer it.
    var mainThread: Bool? = nil
    /// One of the agent's `LaunchOptions.Agent.efforts` ("" its default), one of its `permissions`, and the branch a new
    /// worktree starts from (one of `LaunchOptions.Project.branches`); nil keeps the Mac's choice (`agentsTab`).
    var effort: String? = nil
    var permission: String? = nil
    var baseBranch: String? = nil

    init(agent: String, project: String, task: String, title: String? = nil, plan: Bool = false, worktree: Bool = false,
         model: String? = nil, mainThread: Bool? = nil) {
        self.agent = agent; self.project = project; self.task = task; self.title = title; self.plan = plan; self.worktree = worktree
        self.model = model; self.mainThread = mainThread
    }
}

/// What the phone may choose from to start a session.
struct LaunchOptions: Codable, Equatable, Sendable {
    struct Agent: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var canPlan: Bool
        /// The models the phone may pick for this agent, the Mac's default first; nil from a Mac that keeps the choice.
        var models: [Model]? = nil
        var defaultModel: String? = nil
        /// The agent may delegate, so a session can start as a main thread; nil from a Mac that does not know it.
        var canMainThread: Bool? = nil
        /// The reasoning levels of its default model ("" the agent's own default first) and the access levels a phone may
        /// start it with (never more than "allow edits"), with the Mac's defaults; nil from a Mac without `agentsTab`.
        var efforts: [Model]? = nil
        var defaultEffort: String? = nil
        var permissions: [Model]? = nil
        var defaultPermission: String? = nil
    }

    /// A model an agent can run on: the id the Mac starts it with, and its name as the Mac shows it.
    struct Model: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
    }

    struct Project: Codable, Equatable, Identifiable, Sendable {
        var path: String
        var name: String
        /// A Git repository with commits: it can get its own worktree and branch.
        var canWorktree: Bool
        /// The branches a new worktree can start from, and the one it starts from by default (`agentsTab`).
        var branches: [String]? = nil
        var defaultBase: String? = nil
        var id: String { path }
    }

    var agents: [Agent]
    var projects: [Project]
    var defaultAgent: String?
    var defaultProject: String?
    var defaultPlan: Bool
    var defaultWorktree: Bool
}

/// One request from the phone. `id` is unique per request; `sent` is the phone's clock (seconds since 1970).
struct CompanionRequest: Codable, Equatable, Sendable {
    var id: String
    var sent: Double
    var op: CompanionOp
    var session: String?
    var item: String?
    var text: String?
    var allow: Bool?
    /// A Nook chat, for `chat`, `ask` and `chatStop`.
    var conversation: String?
    var launch: LaunchRequest?
    /// The message of a chat that `inboxSend` answers.
    var replyTo: String?
    /// What `liveActivity` registers.
    var live: LiveActivityRegistration?
    /// The phone's protocol and app version (`CompanionProtocol`), with `hello`, `list` and `subscribe`; nil from a
    /// phone that predates versions.
    var protocolVersion: Int?
    var appVersion: String?
    /// With `send` to a session that works: true takes the message into the running turn now (steering it, as the Mac's
    /// composer does), false or nil puts it in line for after the turn (`CompanionFeature.steer`).
    var steer: Bool?
    /// Pictures that go with `send` or `start` (`CompanionFeature.images`): the Mac saves them and gives the agent their
    /// paths below the words, as its own composer does.
    var images: [CompanionImage]?
    /// With `subscribe` and `ping` (`CompanionFeature.foreground`): the app is in front on the phone right now. Nil from a
    /// phone that does not say, which gets every push as before.
    var foreground: Bool?
    /// What `pullAct` does to the pull request `item`.
    var pullAction: CompanionPullAction? = nil
    /// The new session of `pullWork`.
    var pullWork: PullWorkRequest? = nil
    /// Files that go with `send` or `start` (`CompanionFeature.attachments`): the Mac saves them and gives their
    /// paths below the words, as it does with pictures.
    var attachments: [CompanionFile]? = nil
    /// The chats of `avatars`.
    var items: [String]? = nil
    /// One request to a session's dev server (`CompanionOp.preview`).
    var preview: PreviewRequest? = nil
    /// This phone opens compressed answers (`CompanionWire`): the Mac may compress a large one. Nil from a phone that
    /// cannot, which always gets plain JSON; a Mac without `CompanionFeature.compression` ignores it.
    var compression: Bool? = nil
    /// With `stop`, and `send` that steers: the turn the phone saw running when you tapped (`SessionDigest.turn`). The Mac
    /// stops or steers only that turn, so a Stop that arrives late, or again after a dropped connection, never stops work
    /// that started after it. Nil from an older phone (or when it saw no turn), which acts on what runs now.
    var turn: String? = nil
    /// What `inboxAct` does in the chat `item`.
    var chatAction: InboxAction? = nil
    /// The notification settings `notifySet` changes to.
    var notify: CompanionNotifySettings? = nil
    /// With `decide` (`CompanionFeature.agentsTab`): "always" allows it and what is like it from now on
    /// (`ApprovalChoice`); nil decides by `allow` alone, as an older phone does.
    var decision: String? = nil
    /// With `answer` (`agentsTab`): the answer to every question of the ask (`SessionDigest.Item.questions`), by
    /// question id, one or more options or your own words each.
    var answers: [String: [String]]? = nil
    /// What `chatAct` does to the Nook conversation `conversation`.
    var nookAction: NookChatAction? = nil
    /// With `subscribe`: true when the phone applies incremental `sessionsChanged`/`sessionsRemoved` and
    /// `timelineAppend` updates (`CompanionFeature.sessionDeltas`). Nil from older phones, which keep receiving
    /// full session snapshots and full timeline entries.
    var deltas: Bool? = nil

    init(id: String = UUID().uuidString, sent: Double = Date().timeIntervalSince1970, op: CompanionOp, session: String? = nil,
         item: String? = nil, text: String? = nil, allow: Bool? = nil, conversation: String? = nil, launch: LaunchRequest? = nil,
         replyTo: String? = nil, live: LiveActivityRegistration? = nil, protocolVersion: Int? = nil, appVersion: String? = nil,
         steer: Bool? = nil, images: [CompanionImage]? = nil, foreground: Bool? = nil, pullAction: CompanionPullAction? = nil,
         pullWork: PullWorkRequest? = nil, attachments: [CompanionFile]? = nil, items: [String]? = nil,
         preview: PreviewRequest? = nil) {
        self.id = id; self.sent = sent; self.op = op; self.session = session; self.item = item; self.text = text; self.allow = allow
        self.conversation = conversation; self.launch = launch; self.replyTo = replyTo; self.live = live
        self.protocolVersion = protocolVersion; self.appVersion = appVersion; self.steer = steer; self.images = images
        self.foreground = foreground; self.pullAction = pullAction; self.pullWork = pullWork; self.attachments = attachments
        self.items = items
        self.preview = preview
    }

    /// A request that says which versions this side speaks: `hello`, `list` and `subscribe` carry them.
    static func versioned(_ op: CompanionOp, text: String? = nil) -> CompanionRequest {
        CompanionRequest(op: op, text: text, protocolVersion: CompanionProtocol.version, appVersion: CompanionProtocol.appVersion)
    }
}

enum CompanionError: String, Codable, Sendable {
    case stale, replay, rateLimited, unknownSession, unknownItem, notAllowedFromPhone, badRequest, busy, failed
}

struct CompanionResponse: Codable, Equatable, Sendable {
    var id: String
    var ok: Bool
    var error: CompanionError?
    var macName: String?
    /// What kind of computer answers (`CompanionPlatform`: "macos", "windows" or "linux"), with `hello`, `list` and
    /// `subscribe`; nil from an older Mac, which is a Mac.
    var platform: String? = nil
    var sessions: [SessionDigest]?
    var message: String?
    /// `CompanionFeature` values this Mac understands; nil from a Mac that only knows the first version.
    var features: [String]?
    var launch: LaunchOptions?
    var timeline: [TimelineEntry]?
    var conversations: [ChatDigest]?
    var messages: [ChatLine]?
    /// The id of what a request made: the session of `start`, the conversation of `ask`.
    var created: String?
    var home: HomeDigest?
    var usage: UsageDigest?
    /// The chats of the Chats tab, newest first, and the messages of the one asked for (oldest first).
    var inbox: [InboxChatDigest]?
    var inboxLines: [InboxLine]?
    /// Who is typing in the chat of `inboxLines`, with them; nil from a Mac that does not say.
    var inboxTyping: [InboxTypist]?
    /// Where the Mac can be reached now (`CompanionFeature.routes`), with `hello`, `list` and `subscribe`.
    var endpoints: [CompanionEndpoint]?
    /// The relay the Mac is connected to (`CompanionFeature.relay`), "" when it uses none; with `endpoints`.
    var relay: String?
    /// Set on what the Mac sends by itself over a subscribed connection: 1, 2, 3… The phone ignores one that does not
    /// grow, so an old message played back on the connection cannot turn the list back.
    var seq: Int?
    /// The Mac's protocol version, the oldest phone protocol it still supports, and its app version
    /// (`CompanionProtocol`), with `hello`, `list` and `subscribe`; nil from a Mac that predates versions.
    var protocolVersion: Int?
    var oldestPhone: Int?
    var appVersion: String?
    /// What this phone may do (`CompanionScope` names), with `features`; nil from a Mac without scopes (everything).
    var scopes: [String]?
    /// On an update the Mac sends by itself: the session `timeline` belongs to (`watch`).
    var timelineSession: String? = nil
    /// When set, `timeline` holds only the entries after this one, which replace whatever the phone has after it
    /// (`TimelineDelta`); nil means `timeline` is the whole recent conversation.
    var timelineAfter: String? = nil
    /// The changed files of `diff`, the most changed first.
    var diff: [DiffFileDigest]? = nil
    var terminals: [TerminalDigest]? = nil
    var folder: FolderDigest? = nil
    /// With a `stale` refusal (`CompanionFeature.clock`): the Mac's time (seconds since 1970), so the phone can correct
    /// for its clock (`CompanionClock`).
    var macTime: Double? = nil
    /// Sent once over the live connection when the Mac removes this phone (`CompanionFeature.revoke`): its key is gone
    /// from now on, and the phone has to pair again.
    var revoked: Bool? = nil
    /// Pull requests of `pulls`: the Mac's list, or the linked ones of the session asked for.
    var pulls: [PullDigest]? = nil
    /// The issues of `issues`.
    var issues: [IssueDigest]? = nil
    /// The pull request of `pull`, and of `pullAct` after the action.
    var pull: PullDetailDigest? = nil
    /// On an update the Mac sends by itself: the chat `inboxLines` belong to (`watchChat`).
    var inboxChat: String? = nil
    /// On an update the Mac sends by itself: the Nook conversation `messages` belong to (`watchConversation`).
    var messagesConversation: String? = nil
    /// When set, `messages` holds only the messages after this one, which replace whatever the phone has after it
    /// (`ConversationDelta`); nil means `messages` is the whole conversation.
    var messagesAfter: String? = nil
    /// The words Nook wrote since the last update, for the message it is writing (`ConversationDelta`), instead of the
    /// whole conversation again.
    var messageAppend: ChatAppend? = nil
    /// The pictures of `avatars`; a chat without one (any more) is left out.
    var avatars: [ChatAvatar]? = nil
    /// With `history`: where the next page starts, nil on the last page.
    var cursor: String? = nil
    /// The piece of a file `fileData` asked for.
    var fileChunk: FileChunk? = nil
    /// With `timeline` asked with `item`: `timeline` is the page before that entry, not the recent conversation.
    var timelineBefore: String? = nil
    /// With `inboxOlder`: `inboxLines` is the page before this message, not the newest messages.
    var inboxBefore: String? = nil
    /// The photos of `inboxMedia`; a message without one (any more) is left out.
    var inboxMedia: [InboxMedia]? = nil
    /// The chat's info of `inboxInfo`.
    var inboxInfo: InboxChatInfo? = nil
    /// The chats `inboxSearch` found, the best first.
    var inboxFound: [InboxChatDigest]? = nil
    /// With `inboxChat`, `inboxOlder` and a watched chat: the chat's app may have older messages than these.
    var inboxMore: Bool? = nil
    /// The entry `entry` asked for, in full (cut at `TimelineEntry.fullLimit`).
    var entryText: String? = nil
    /// The notification settings of `notifySettings`, and of `notifySet` after the change.
    var notify: CompanionNotifySettings? = nil
    /// The Nook conversations `chatSearch` found, newest first (`CompanionFeature.nookChats`).
    var conversationsFound: [ChatDigest]? = nil
    /// With `conversations` (`CompanionFeature.nookChats`): how many conversations wait in the archive.
    var conversationsArchived: Int? = nil
    /// The choices of Nook's composer, for `nookComposer` and after `nookComposerSet` (`CompanionFeature.nookComposer`).
    var nookComposer: NookComposerDigest? = nil
    /// The steps on offer after `suggestionAct`, as they are now (nil once put away).
    var suggestion: ActionSuggestionDigest? = nil
    /// What a session's branch needs, for `git` and after `gitAct` (`CompanionFeature.gitQuick`).
    var gitQuick: GitQuickDigest? = nil
    /// The scheduled tasks of `tasks`, and of `taskAct` after the change (`CompanionFeature.scheduledTasks`).
    var tasks: [ScheduledTaskDigest]? = nil
    /// What `machine` found: who logs in over SSH there and whether it is ready.
    var machine: MachineDigest? = nil
    /// A session's dev servers (`servers`), and the server's answer to one `preview` request, or a piece of it.
    var servers: [PreviewServerDigest]? = nil
    var preview: PreviewAnswer? = nil
    /// Incremental text appended to the last streaming entry of `timelineSession` (`CompanionFeature.sessionDeltas`).
    var timelineAppend: TimelineAppend? = nil
    /// Incremental session list updates over a subscribed connection (`CompanionFeature.sessionDeltas`): sessions that
    /// were added or changed, ids that were removed, and optionally the new id order when positions changed.
    var sessionsChanged: [SessionDigest]? = nil
    var sessionsRemoved: [String]? = nil
    var sessionsOrder: [String]? = nil

    static func failure(_ id: String, _ error: CompanionError, message: String? = nil) -> CompanionResponse {
        CompanionResponse(id: id, ok: false, error: error, message: message)
    }
}

/// What kind of computer a phone is paired with: a Mac, or Nook on Windows or Linux (`CompanionResponse.platform`).
/// The phone names it and shows its icon by it; a computer that does not say is a Mac (it predates Nook elsewhere).
enum CompanionPlatform: String, CaseIterable, Sendable {
    case mac = "macos"
    case windows
    case linux
    /// A platform this phone does not know yet.
    case other

    /// What this Mac says it is.
    static let wireMac = CompanionPlatform.mac.rawValue

    init(_ text: String?) {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { self = .mac; return }
        switch text {
        case "macos", "mac", "darwin": self = .mac
        case "windows": self = .windows
        case "linux": self = .linux
        default: self = .other
        }
    }

    var isMac: Bool { self == .mac }

    /// The icon of this kind of computer, named the SF Symbol way (drawn through `Image(icon:)`: Lucide's laptop for a
    /// Mac, its monitor for a PC).
    var symbol: String { isMac ? "laptopcomputer" : "display" }
}

/// What the phone is told about a session that matters now. Titles and excerpts are cut: the phone is not a log viewer.
struct SessionDigest: Codable, Equatable, Identifiable, Sendable {
    /// What waits on you in this session.
    struct Item: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case approval, question }
        var id: String
        var kind: Kind
        var title: String
        var detail: String
        /// The phone may allow this one. When false it can only deny it or leave it to the Mac.
        var canAllow: Bool
        var options: [String]
        /// A question's option previews (a mock-up or code snippet per option, in the code font), one per `options`
        /// entry, empty for an option without one. Nil when no option has one, and from an older Mac; an older phone
        /// leaves it unread.
        var optionPreviews: [String]? = nil

        /// An approval the agent can remember: "Always allow" is offered (`CompanionRequest.decision`, `agentsTab`).
        var canAlways: Bool? = nil
        /// Every question of a question item, with its options and whether several may be picked (`agentsTab`); nil
        /// from an older Mac, which only sends a single question in `title` and `options`.
        var questions: [SessionQuestion]? = nil

        /// The most of one preview that travels: a phone-sized mock-up.
        static let previewLimit = 1_200

        /// Previews as they travel: each cut at `previewLimit`, nil when every one is empty.
        static func previews(_ previews: [String]) -> [String]? {
            guard previews.contains(where: { !$0.isEmpty }) else { return nil }
            return previews.map { $0.count > previewLimit ? String($0.prefix(previewLimit)) + "…" : $0 }
        }
    }

    var id: String
    var title: String
    var agent: String
    /// `AgentAttention` raw value: approval, input, failed, limited, working, ready, idle, finished.
    var attention: String
    var folder: String
    var branch: String?
    var updated: Double
    var excerpt: String
    var items: [Item]
    /// The phone can send this session a message or stop it. False for an agent running in a terminal on the Mac: the phone
    /// sees it and decides its approvals, but the conversation stays in the terminal. nil (an older Mac) means yes.
    var canSend: Bool? = nil
    /// The model the session runs on, when the Mac knows it (for the Live Activity).
    var model: String? = nil
    /// `SessionAction` raw values the phone may take on this session; nil from a Mac without `CompanionFeature.manage`.
    var actions: [String]? = nil
    /// The running turn can take a message right now (`CompanionRequest.steer`); nil from a Mac without
    /// `CompanionFeature.steer`, false while it cannot (idle, waiting on you, or an agent that cannot be steered).
    var canSteer: Bool? = nil
    /// When the usage limit that stopped this session resets (seconds since 1970), while it holds and the Mac knows;
    /// "until the limit resets" snoozes until then (`SessionAction.snoozeLimitReset`).
    var limitResetsAt: Double? = nil
    /// The turn that runs now, as an opaque id that changes with every turn; nil while none runs, and from an older Mac.
    /// The phone sends it back with a Stop or a steer (`CompanionRequest.turn`), so either reaches only this turn.
    var turn: String? = nil
    /// The project the Mac's Agents list groups this session under (`InboxProject.key`): an agent's own worktree under
    /// the repository it was made from, "" for none (a scratch folder, your home). nil from an older Mac: `folder` then.
    var project: String? = nil
    /// Where it sits in the Mac's Agents list (`CompanionFeature.agentsTab`, `SessionShelf`): pinned, settled, and
    /// snoozed until then (seconds since 1970) while that hides it. Nil from an older Mac.
    var pinned: Bool? = nil
    var settled: Bool? = nil
    var snoozedUntil: Double? = nil
    /// The folder it works in, in full, for "Copy path" (`agentsTab`).
    var path: String? = nil
    /// The composer's effort, mode and model choices (`agentsTab`); nil when the session has none to change.
    var controls: SessionControls? = nil
    /// Messages that wait in line for after the turn, oldest first (`agentsTab`); nil when none wait.
    var queued: [QueuedDigest]? = nil
    /// The agent as `LaunchOptions.Agent.id`, so the phone can offer that agent's models; nil from an older Mac and for
    /// an agent outside Nook.
    var agentID: String? = nil
    /// The model you chose for the session (a `LaunchOptions.Model` id, "" for the agent's default), unlike `model`,
    /// which is the one it runs on; nil from an older Mac and for an agent outside Nook.
    var modelChoice: String? = nil
    /// The message you will likely send next, as the Mac's composer shows it in grey after a finished turn
    /// (`NextPromptSuggestion`); nil while there is none, and from an older Mac. Cut at `nextPromptLimit`.
    var nextPrompt: String? = nil
    /// The sessions related to this one, as the Lineage control in the Mac's session header lists them
    /// (`LineageGroups`): its parent, the forks and comparisons made from it, the tasks it delegated (working, then ended)
    /// and its side chats. Nil when there are none, and from an older Mac.
    var lineage: [LineageDigest]? = nil
    /// What Nook could do next for this session's last turn (`CompanionFeature.actionSuggestions`).
    var suggestion: ActionSuggestionDigest? = nil
    /// Where the Mac's Agents list shows it (`SessionListPlace`), so the phone lists the sessions exactly as the Mac's
    /// sidebar does; nil for a session that list does not show, and from an older Mac (the phone then shelves it itself).
    var place: SessionListPlace? = nil
    /// The lines the session changed, as the Mac's row shows them on its third line ("+120 −8"); nil while it changed
    /// none, and from an older Mac.
    var linesAdded: Int? = nil
    var linesRemoved: Int? = nil

    static let nextPromptLimit = 600
}

extension SessionDigest {
    /// The project to group this session under on the phone (`ProjectGroups`): the Mac's own, else its folder.
    var projectKey: String { project ?? folder }
}

extension LiveActivitySnapshot {
    /// The session as a Live Activity shows it. `includeTitle` false keeps the title and folder out (they travel through
    /// Apple when the Mac pushes), as `PushSettings.includeTitle` does for notifications.
    init(digest: SessionDigest, includeTitle: Bool = true) {
        self.init(session: digest.id, project: includeTitle ? digest.folder : "", title: includeTitle ? digest.title : "",
                  agent: digest.agent, model: digest.model ?? "",
                  phase: LiveActivityPhase(attention: digest.attention, waiting: !digest.items.isEmpty))
    }
}

/// One step of a session's conversation, oldest first.
struct TimelineEntry: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case user, assistant, tool, change, error, notice }
    var id: String
    var kind: Kind
    var text: String
    /// The tool's name, or the file of a change; `compacted` on the note that the agent's context was compacted.
    var detail: String?
    var date: Double
    var failed: Bool
    /// What a step gave back (a command's output, what a search found, a change's patch), its end clipped to
    /// `outputLimit`, for the step to open to on the phone; nil when there was none or from a Mac that does not send it.
    var output: String? = nil
    /// `text` was cut at `CompanionConstants.lineLimit`: the phone can ask for all of it (`CompanionOp.entry`). Nil from a
    /// Mac without `CompanionFeature.fullTranscript`.
    var clipped: Bool? = nil

    /// The most of one entry `CompanionOp.entry` sends: well inside `CompanionConstants.maxFrame` once sealed.
    static let fullLimit = 100_000

    /// How much of a step's output travels: its last lines, enough to see how it ended.
    static let outputLimit = 900

    /// The end of a step's output, at most `outputLimit` characters, starting at a line; nil when it is empty.
    static func outputTail(_ output: String?) -> String? {
        guard let output else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > outputLimit else { return trimmed }
        let tail = trimmed.suffix(outputLimit)
        let fromLine = tail.firstIndex(of: "\n").map { tail[tail.index(after: $0)...] } ?? tail
        return "…\n" + fromLine
    }

    /// The `detail` of a compaction note, which the phone shows as a quiet word across the conversation rather than as
    /// a line of the work.
    static let compacted = "compacted"
}

/// One of Nook's own chats in the list.
struct ChatDigest: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var updated: Double
    /// Nook is writing an answer.
    var busy: Bool
    /// A plan or a draft waits for you (on the Mac).
    var waiting: Bool
    var preview: String
    /// The list's flags as on the Mac (`CompanionFeature.nookChats`); nil from an older Mac.
    var pinned: Bool? = nil
    var archived: Bool? = nil
    /// An answer came that you did not read yet.
    var unread: Bool? = nil
    /// When the conversation began (seconds since 1970).
    var created: Double? = nil
    /// A scheduled task's run: without a search the list shows it only while it asks something of you.
    var scheduled: Bool? = nil
    /// The questions that wait in line for the answer Nook is writing, oldest first (at most `NookChatSections.maxQueued`).
    var queued: [String]? = nil
    /// What Nook could do next for its last answer (`CompanionFeature.actionSuggestions`).
    var suggestion: ActionSuggestionDigest? = nil
}

/// A proposed action plan attached to a Nook chat message (`CompanionFeature.actionCards`), so the phone can inspect
/// every step and approve or cancel it directly instead of deferring to the Mac.
struct ChatPlanCard: Codable, Equatable, Sendable {
    struct Step: Codable, Equatable, Identifiable, Sendable {
        var id: Int
        var text: String
        var tag: String
        var included: Bool
        /// "pending", "running", "done", "verified", "failed", "duplicate", "skipped"
        var state: String
        var detail: String? = nil
    }

    /// "waiting", "running", "done", "failed", "cancelled"
    var state: String
    var summary: String? = nil
    var steps: [Step]
    /// Whether this phone may run the plan right now (requires `approve` and `fullControl`).
    var canRun: Bool
    /// True when enabling `fullControl` on the Mac would unlock running this plan from the phone.
    var needsFullControl: Bool? = nil
}

/// A mail draft attached to a Nook chat message (`CompanionFeature.actionCards`), so the phone can review and send or
/// dismiss it directly.
struct ChatMailCard: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var to: String
    var cc: String? = nil
    var subject: String
    var body: String
    /// "draft", "sending", "sent", "opened", "dismissed", "failed"
    var state: String
    var error: String? = nil
    /// Whether this phone may send this draft right now (requires `approve` and `fullControl`).
    var canSend: Bool
    /// True when enabling `fullControl` on the Mac would unlock sending this draft from the phone.
    var needsFullControl: Bool? = nil
}

/// One message of a Nook chat.
struct ChatLine: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var fromNook: Bool
    var text: String
    var date: Double
    var streaming: Bool
    /// What Nook is doing while the answer has no text yet ("Looking in your calendar…").
    var status: String
    var failed: Bool
    /// The answer carries something only the Mac can render (e.g. a chart or interactive page).
    var onMac: Bool
    /// A proposed action plan on this message (`CompanionFeature.actionCards`); nil when none or from an older Mac.
    var plan: ChatPlanCard? = nil
    /// Mail drafts attached to this message (`CompanionFeature.actionCards`); nil when none or from an older Mac.
    var mails: [ChatMailCard]? = nil
}

/// One chat of the Chats tab on the Mac: a WhatsApp chat through the linked phone, or a chat collected from another chat
/// app's notifications (Telegram, Messages, Slack…).
struct InboxChatDigest: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// The app's source id ("whatsapp", "telegram").
    var app: String
    /// The app's name ("Telegram").
    var appName: String
    var name: String
    /// The newest message, with who wrote it in a group ("Jan: dinner?").
    var preview: String
    var last: Double
    var unread: Int
    /// Your own words can go to this chat from the phone (a WhatsApp chat); any other is answered in its own app.
    var canSend: Bool
    /// The newest message is yours: how far it got ("pending", "sent", "delivered", "read", "failed"); nil for theirs.
    var ticks: String?
    /// Read in Nook but still unread in the app itself (WhatsApp): "Mark as read" can still tell the app.
    var waitsInApp: Bool
    /// Who is typing in it now, the first to start first; nil from a Mac that does not say.
    var typing: [InboxTypist]? = nil
    /// Which picture the chat has (`ChatAvatar.version`), so the phone asks for it once and again only when it changes;
    /// nil when it has none or the Mac does not say (`CompanionFeature.avatars`).
    var avatar: String? = nil
    /// What can be done in it besides reading (`InboxAbility` names); nil from a Mac without `CompanionFeature.chatActions`.
    var abilities: [String]? = nil
    /// Which list it shows in, as on the Mac: "chats", "status" (an app's status updates) or "channels"; nil is "chats".
    var kind: String? = nil
    /// Pinned in Nook: on top of the list, under "Pinned".
    var pinned: Bool? = nil
    /// Pinned or muted in its app itself, where Nook can tell.
    var pinnedInApp: Bool? = nil
    var mutedInApp: Bool? = nil
    /// Muted as the row shows it: in Nook, or in its app while Nook follows the app. Nil from an older Mac: the phone
    /// falls back to `mutedInApp`, which stays what the app's own mute action reads.
    var muted: Bool? = nil
    /// A group (several people), so its messages say who wrote them.
    var group: Bool? = nil
    /// The account it is in, while its app has more than one linked.
    var account: String? = nil
    /// Its app says something about the chat itself (members, a description, a bio): `inboxInfo` has it.
    var hasInfo: Bool? = nil
    /// What Nook could do next for what was said in the chat (`CompanionFeature.actionSuggestions`).
    var suggestion: ActionSuggestionDigest? = nil
    /// The icon of what came with the newest message (a photo, a voice message, a poll, a call), named the SF Symbol
    /// way; nil for plain text and from a Mac that does not say.
    var previewSymbol: String? = nil
    /// Who `preview` starts with ("Jan"), so the icon goes after "Jan: "; nil when it names no one.
    var previewSender: String? = nil
}

/// A chat's own picture (a contact's or a group's photo), as a small square JPEG.
struct ChatAvatar: Codable, Equatable, Sendable {
    /// The chat's id (`InboxChatDigest.id`).
    var chat: String
    /// The same as `InboxChatDigest.avatar` when it was made.
    var version: String
    /// Base64 JPEG, `side` pixels square; a PNG with its transparency for an app's icon (`appPrefix`).
    var jpeg: String

    /// `avatars` with `CompanionFeature.appIcons` also takes "app:<app id>" (`InboxChatDigest.app`): the icon of that chat
    /// app as the Mac shows it, so the phone draws the real app logo on a chat.
    static let appPrefix = "app:"

    /// The pixel size of a picture: a 40-point avatar on a 3x screen, with room.
    static let side = 120
    /// How many pictures one `avatars` request asks for, so the answer stays well under a frame.
    static let batch = 8
    /// What one picture may weigh before base64: a batch stays well under `CompanionConstants.maxFrame`.
    static let maxBytes = 16 * 1024
}

/// Someone typing in a chat, as the Mac's `ChatTypist`.
struct InboxTypist: Codable, Equatable, Sendable {
    /// Their name in a group; empty in a private chat, whose name already says who.
    var name: String
    /// "text", "recording" or "uploading".
    var kind: String
}

/// One person and how far your message got with them, as the Mac's `ChatReader`: "sent" (not yet), "delivered" or
/// "read", and when, where the app says.
struct InboxReader: Codable, Equatable, Sendable {
    var name: String
    var receipt: String
    var date: Double?
}

/// One message of a chat in the Chats tab, oldest first.
struct InboxLine: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var text: String
    var date: Double
    /// In a group: who wrote it. Empty in a private chat and for your own.
    var sender: String
    var fromMe: Bool
    /// A file that came with it, by its name or kind ("Photo"); it opens on the Mac.
    var attachment: String?
    /// Your own message's ticks, as in `InboxChatDigest.ticks`.
    var ticks: String?
    /// The message it answers: who wrote it and the start of its text.
    var quoteSender: String?
    var quoteText: String?
    /// The emoji on it, the most used first ("👍 2").
    var reactions: [String]
    /// Your own message: who has it and who read it (in a private chat the other person), as the message's info on the
    /// Mac lists them; nil when the app says nothing per person, or from a Mac that does not send it.
    var readers: [InboxReader]? = nil
    /// The emoji you put on it yourself (`CompanionFeature.chatActions`), so tapping it again takes it back.
    var myReactions: [String]? = nil
    /// Its app says it was changed after it was sent.
    var edited: Bool? = nil
    /// Deleted for everyone: it keeps its place and says so.
    var deleted: Bool? = nil
    /// Someone came into the group or left, or the group changed: a centred line instead of a bubble, `text` says it.
    var notice: Bool? = nil
    /// A poll this message asks.
    var poll: InboxPoll? = nil
    /// What its file is ("photo", "video", "gif", "sticker", "audio", "voice", "file"); nil for none.
    var media: String? = nil
    /// The version of its photo the Mac can send (`inboxMedia`); nil when it has none (yet).
    var thumb: String? = nil
    /// How long an audio or voice message lasts.
    var seconds: Double? = nil
    /// Shown before its app has it back: it can be copied, nothing else.
    var local: Bool? = nil
}

/// Nook's home on the phone, as the notch shows it on the Mac.
struct HomeDigest: Codable, Equatable, Sendable {
    /// A row of "For you": an agent that waits, the next meeting, a connection that needs you.
    struct Line: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var subtitle: String
        /// "symbol:<SF Symbol>", "agent:<agent name>" or "source:<connection id>".
        var icon: String
        /// "iris", "mint", "amber" or "coral".
        var tone: String
        /// What a tap opens on the phone: the session (its `SessionDigest.id`) or the chat (its `InboxChatDigest.id`)
        /// the row is about; nil from an older Mac or for a row about neither (the phone then opens Agents for an
        /// agent's row).
        var session: String? = nil
        var chat: String? = nil
    }

    struct Event: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var start: Double
        var end: Double
        var location: String
        var calendar: String
    }

    struct Track: Codable, Equatable, Sendable {
        var title: String
        var artist: String
        var album: String
        var app: String
        var playing: Bool
        /// Seconds into the track when the Mac answered, and its length (0 when unknown).
        var position: Double
        var duration: Double
    }

    var lines: [Line]
    var events: [Event]
    var suggestions: [String]
    var track: Track?
    var accounts: [UsageDigest.Account]
    /// A new version of Nook the Mac can install (`CompanionFeature.installUpdate`); nil when there is none.
    var update: UpdateOffer? = nil
}

/// A Nook update on the Mac, as the phone's home shows it.
struct UpdateOffer: Codable, Equatable, Sendable {
    var version: String
    /// "available", "installing", "readyToRestart" (waits for agents) or "failed".
    var state: String
    /// How many changes it brings (pull requests or commits); 0 when unknown.
    var changes: Int
    /// How far the download is (0…1), while it downloads.
    var progress: Double? = nil
}

/// What Settings › Usage shows: the limits of every account, then what Nook's sessions used.
struct UsageDigest: Codable, Equatable, Sendable {
    struct Limit: Codable, Equatable, Identifiable, Sendable {
        var label: String
        var percent: Double
        var resetsAt: Double?
        /// Shown instead of a reset time ("starts with your next message").
        var note: String?
        /// How long the window lasts in seconds, when known: with `resetsAt` it places an even pace.
        var duration: Double?
        var id: String { label }
    }

    struct Account: Codable, Equatable, Identifiable, Sendable {
        var id: String
        /// The agent's short name ("Claude", "Codex").
        var agent: String
        /// The account's name ("Work", "Personal").
        var account: String
        var limits: [Limit]
    }

    struct Day: Codable, Equatable, Identifiable, Sendable {
        var day: Double
        var agent: String
        var tokens: Int
        var id: String { "\(day)|\(agent)" }
    }

    struct Model: Codable, Equatable, Identifiable, Sendable {
        var agent: String
        var model: String
        var sessions: Int
        var tokens: Int
        var cost: Double?
        var id: String { agent + "|" + model }
    }

    var accounts: [Account]
    var range: String
    var sessions: Int
    var completed: Int
    var failed: Int
    var running: Int
    var inputTokens: Int
    var outputTokens: Int
    var cacheTokens: Int
    var cost: Double?
    var days: [Day]
    var models: [Model]
}

/// The computer that answers `machine`: the user SSH logs in as there (in WSL on Windows), whether a tunnel can open
/// now, the agents its login shell finds, and what is missing as a code (`MachineDigest.Missing`) when it is not ready.
struct MachineDigest: Codable, Equatable, Sendable {
    var user: String = ""
    var ready: Bool = false
    var agents: [String] = []
    var message: String? = nil

    /// The codes of `message` (`machine_host::missing` in the Windows and Linux app).
    enum Missing: String, Sendable {
        /// Windows: WSL has no Linux distribution yet.
        case wsl
        /// Windows: the distribution has no user of its own yet.
        case linuxUser
        /// Windows: the SSH server is not installed in WSL yet.
        case sshInWsl
        /// Linux: no SSH server listens there.
        case sshServer
    }

    init(user: String = "", ready: Bool = false, agents: [String] = [], message: String? = nil) {
        self.user = user; self.ready = ready; self.agents = agents; self.message = message
    }

    /// Every field may be missing: a newer computer may leave out what an older one sends.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        agents = try c.decodeIfPresent([String].self, forKey: .agents) ?? []
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }
}

// MARK: Framing

/// Messages travel as a 4-byte big-endian length followed by that many bytes. A frame over the limit closes the connection.
struct CompanionFrameReader: Sendable {
    private(set) var buffer = Data()
    private(set) var overflowed = false

    mutating func feed(_ data: Data) -> [Data] {
        guard !overflowed else { return [] }
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            if length > CompanionConstants.maxFrame { overflowed = true; buffer.removeAll(); return frames }
            guard buffer.count >= 4 + length else { break }
            frames.append(buffer.subdata(in: buffer.startIndex.advanced(by: 4)..<buffer.startIndex.advanced(by: 4 + length)))
            buffer = Data(buffer.dropFirst(4 + length))
        }
        return frames
    }

    /// Takes in `data` and returns the first whole frame, leaving everything after it in `buffer`: for a connection where
    /// only the first message is a frame and the rest is a tunnel's (`CompanionOp.tunnel`).
    mutating func firstFrame(_ data: Data) -> Data? {
        guard !overflowed else { return nil }
        buffer.append(data)
        guard buffer.count >= 4 else { return nil }
        let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        if length > CompanionConstants.maxFrame { overflowed = true; buffer.removeAll(); return nil }
        guard buffer.count >= 4 + length else { return nil }
        let frame = buffer.subdata(in: buffer.startIndex.advanced(by: 4)..<buffer.startIndex.advanced(by: 4 + length))
        buffer = Data(buffer.dropFirst(4 + length))
        return frame
    }

    /// What came after the frames read so far, taken out.
    mutating func takeRest() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    static func frame(_ payload: Data) -> Data? {
        guard payload.count <= CompanionConstants.maxFrame else { return nil }
        let n = payload.count
        return Data([UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]) + payload
    }
}

// MARK: Rules

/// What the Mac checks before it looks at what a request asks for.
struct RequestGuard: Sendable {
    private var seen = DeliveryLog(capacity: 200)
    private var rate = RateWindow(limit: 120, window: 60)
    /// A preview's page loads a hundred requests or more: they have a budget of their own, and their ids a log of their
    /// own, so they neither use up the other requests' rate nor push the ids of those out of the replay log.
    private var previewSeen = DeliveryLog(capacity: 4000)
    private var previewRate = RateWindow(limit: PreviewPolicy.requestsPerMinute, window: 60)

    /// nil when the request may go on.
    mutating func admit(_ request: CompanionRequest, now: Date) -> CompanionError? {
        if abs(now.timeIntervalSince1970 - request.sent) > CompanionConstants.freshness { return .stale }
        if request.op == .preview {
            if case .limited = previewRate.admit(now: now) { return .rateLimited }
            if seen.contains(request.id) || !previewSeen.record(request.id) { return .replay }
            return nil
        }
        if case .limited = rate.admit(now: now) { return .rateLimited }
        if previewSeen.contains(request.id) || !seen.record(request.id) { return .replay }
        return nil
    }

    /// A request that failed in passing (`failed`, `busy`) may come again with the same id: it is no repeat then.
    mutating func forget(_ request: CompanionRequest) {
        if request.op == .preview { previewSeen.forget(request.id) } else { seen.forget(request.id) }
    }

    /// For a request whose id already has an answer (`CommandReceipts`): it must still be fresh and within the rate,
    /// but being a repeat is the point.
    mutating func admitRetry(_ request: CompanionRequest, now: Date) -> CompanionError? {
        if abs(now.timeIntervalSince1970 - request.sent) > CompanionConstants.freshness { return .stale }
        if case .limited = rate.admit(now: now) { return .rateLimited }
        return nil
    }
}

enum CompanionPolicy {
    /// Whether an approval may be allowed from the phone. With `fullControl` (opt-in per device in Settings), every
    /// approval may be allowed from the phone; otherwise only safe commands and file reads/edits in the session's folder.
    static func canAllow(tool: String, commandIsSafe: Bool?, fullControl: Bool = false) -> Bool {
        if fullControl { return true }
        switch tool {
        case "Bash", "bash", "shell", "command", "Shell": return commandIsSafe == true
        case "Read", "Glob", "Grep", "LS", "Edit", "MultiEdit", "Write", "NotebookEdit", "fileChange": return true
        default: return false
        }
    }

    static func excerpt(_ text: String) -> String {
        cut(text, limit: CompanionConstants.excerptLimit)
    }

    /// A line of a conversation, cut at `limit` characters.
    static func clip(_ text: String, limit: Int = CompanionConstants.lineLimit) -> String {
        cut(text, limit: limit)
    }

    /// Whether `clip` cut `clipped`: a cut line is `limit` characters and the ellipsis, anything shorter went whole.
    static func wasClipped(_ clipped: String, limit: Int = CompanionConstants.lineLimit) -> Bool {
        clipped.count > limit
    }

    /// `text` without carriage returns and surrounding white space, cut at `limit` characters. Only its start is read: an
    /// agent's answer can run to hundreds of kilobytes, and the session list makes an excerpt of 25 of them every second.
    private static func cut(_ text: String, limit: Int) -> String {
        let start = text.drop(while: \.isWhitespace)
        let head = start.prefix(limit * 2 + 16)
        let more = head.endIndex < start.endIndex
        let flat = String(head).replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard more || flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "…"
    }

    /// The newest items whose JSON together stays within `budget` bytes, oldest first, so one answer always fits in a frame.
    static func newestFitting<T: Encodable>(_ items: [T], budget: Int = CompanionConstants.linesBudget) -> [T] {
        let encoder = JSONEncoder()
        var used = 0
        var kept: [T] = []
        for item in items.reversed() {
            let size = (try? encoder.encode(item).count) ?? budget
            if used + size > budget { break }
            used += size
            kept.append(item)
        }
        return kept.reversed()
    }

    /// A message from the phone is capped like a draft; control characters other than newline and tab are removed.
    static func cleanMessage(_ text: String) -> String? {
        let kept = text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
        let clean = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 8_000 else { return nil }
        return clean
    }
}

/// A paired device as the Mac stores it (without the key, which lives in the Keychain).
struct PairedDevice: Codable, Equatable, Identifiable, Sendable {
    /// A public identifier of the key (first 8 bytes of its SHA-256 as hex); the phone sends it so the Mac knows which key to try.
    var id: String
    var name: String
    var pairedAt: Date
    var lastSeen: Date?
    /// Where pushes go; nil until the phone allowed notifications. Environment matters: a development build has sandbox tokens.
    var pushToken: String?
    var pushProduction: Bool?
    /// Which service the token belongs to: nil for Apple's (an iPhone), "fcm" for Firebase Cloud Messaging (Nook on
    /// Android), whose pushes always go through the relay (`RelayPushRequest.service`).
    var pushService: String?
    /// Live Activities (`LiveActivityRegistration`): false once the phone turned them off; nil until it said anything.
    var liveActivities: Bool?
    /// The push-to-start token, and the update token of each activity on the phone by session id.
    var liveStartToken: String?
    var liveTokens: [String: String]?
    var liveProduction: Bool?
    /// What the phone said it runs (`CompanionProtocol`): its protocol and app version; nil until it said so.
    var protocolVersion: Int?
    var appVersion: String?
    /// What it may do (`CompanionScope` names, `grantedScopes`); nil for a phone paired before scopes: everything.
    var scopes: [String]?
    /// The public half of the phone's device key (X9.63, base64; `CompanionDeviceKey`): once set, the Mac takes only
    /// requests signed with it. Nil until the phone bound one (an older app never does).
    var deviceKey: String?

    init(id: String, name: String, pairedAt: Date, lastSeen: Date? = nil, pushToken: String? = nil, pushProduction: Bool? = nil) {
        self.id = id; self.name = name; self.pairedAt = pairedAt; self.lastSeen = lastSeen
        self.pushToken = pushToken; self.pushProduction = pushProduction
    }

    /// Most activity tokens a device keeps; iOS shows only a few activities per app anyway.
    static let maxLiveTokens = 20

    /// Takes in what the phone registered (already checked with `isValid`).
    mutating func apply(_ registration: LiveActivityRegistration) {
        switch registration.kind {
        case .pushToStart:
            liveActivities = true
            liveStartToken = registration.token?.lowercased()
            liveProduction = registration.production
        case .activity:
            guard let session = registration.session, let token = registration.token else { return }
            liveActivities = true
            liveProduction = registration.production
            var tokens = liveTokens ?? [:]
            if tokens[session] == nil, tokens.count >= Self.maxLiveTokens, let dropped = tokens.keys.sorted().first { tokens[dropped] = nil }
            tokens[session] = token.lowercased()
            liveTokens = tokens
        case .ended:
            guard let session = registration.session else { return }
            liveTokens?[session] = nil
        case .off:
            liveActivities = false
            liveStartToken = nil
            liveTokens = nil
        }
    }

    /// Whether the Mac has anything to send Live Activity pushes to.
    var wantsLiveActivities: Bool { liveActivities != false && (liveStartToken != nil || !(liveTokens ?? [:]).isEmpty) }

    static func identifier(forKey key: Data) -> String {
        PureSHA256.hash(key).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension Array where Element == SessionDigest {
    /// Sessions that wait on you (an approval or a question), for the app badge.
    var needingYou: Int { filter { !$0.items.isEmpty }.count }
}

/// A picture from the phone: a JPEG, base64, small enough to travel in one frame (`CompanionImage.maxBytes`).
struct CompanionImage: Codable, Equatable, Sendable {
    var jpeg: String

    /// What one picture may weigh before base64, and how many go with one message: together well under `maxFrame`.
    static let maxBytes = 90 * 1024
    static let maxCount = 2

    /// The picture's bytes when they are a JPEG within the limit; nil for anything else.
    var data: Data? {
        guard let data = Data(base64Encoded: jpeg), data.count <= Self.maxBytes,
              data.count > 3, data.prefix(3) == Data([0xFF, 0xD8, 0xFF]) else { return nil }
        return data
    }
}

/// One file a session changed, as the phone's review shows it: its path, how it changed, its lines and its patch (cut
/// at `maxPatch`, `truncated` then).
struct DiffFileDigest: Codable, Equatable, Identifiable, Sendable {
    var path: String
    /// added, modified, deleted, renamed or untracked.
    var kind: String
    var added: Int?
    var removed: Int?
    var patch: String?
    var truncated: Bool

    var id: String { path }

    /// What one file's patch, and all of them together, may take in one answer.
    static let maxPatch = 40 * 1024
    static let maxTotal = 150 * 1024
}

/// New words at the end of the message Nook is writing: `text` goes after the first `at` characters (Unicode scalars) of
/// that message, and `streaming` and `status` replace its own.
struct ChatAppend: Codable, Equatable, Sendable {
    var id: String
    var at: Int
    var text: String
    var streaming: Bool
    var status: String
}

/// How the open Nook conversation travels after the first answer to `watchConversation`, so it stays quick on a slow or
/// shaky connection: while Nook writes only its new words go (`ChatAppend`, a few bytes), otherwise only the messages
/// after the last one both sides have alike. The phone checks that each change builds on what it has; when it does not
/// (it missed one), it asks for the conversation again.
enum ConversationDelta {
    enum Change: Equatable {
        /// Nothing the phone does not have.
        case same
        case append(ChatAppend)
        /// `lines` go after the message `after`; nil `after`: `lines` is the whole conversation.
        case tail(after: String?, lines: [ChatLine])
    }

    /// What to send to move a phone that has `old` (nil: nothing yet) to `new`.
    static func change(from old: [ChatLine]?, to new: [ChatLine]) -> Change {
        guard let old else { return .tail(after: nil, lines: new) }
        if old == new { return .same }
        if let append = append(from: old, to: new) { return .append(append) }
        // Only when both start at the same message: once the Mac's window of the newest messages moved on (the oldest
        // dropped off), the phone takes the whole conversation, or it would keep what the Mac no longer has.
        guard let first = new.first, old.first?.id == first.id else { return .tail(after: nil, lines: new) }
        let start = 0
        var shared = 0
        while shared < new.count, start + shared < old.count, old[start + shared] == new[shared] { shared += 1 }
        guard shared > 0 else { return .tail(after: nil, lines: new) }
        return .tail(after: new[shared - 1].id, lines: Array(new[shared...]))
    }

    /// Only the last message changed, and only by words added at its end (and its streaming or status).
    private static func append(from old: [ChatLine], to new: [ChatLine]) -> ChatAppend? {
        guard old.count == new.count, let before = old.last, let after = new.last, before.id == after.id,
              old.dropLast() == new.dropLast(), before.fromNook == after.fromNook, before.date == after.date,
              before.failed == after.failed, before.onMac == after.onMac,
              before.plan == after.plan, before.mails == after.mails else { return nil }
        let had = before.text.unicodeScalars, has = after.text.unicodeScalars
        guard has.count >= had.count, has.starts(with: had) else { return nil }
        var added = String.UnicodeScalarView()
        added.append(contentsOf: has.dropFirst(had.count))
        return ChatAppend(id: after.id, at: had.count, text: String(added), streaming: after.streaming, status: after.status)
    }

    /// The phone's conversation after an update; nil when the update does not build on what it has (ask again).
    static func apply(lines: [ChatLine]?, after: String?, append: ChatAppend?, to old: [ChatLine]?) -> [ChatLine]? {
        if let append {
            guard var current = old, var last = current.last, last.id == append.id, last.text.unicodeScalars.count == append.at else { return nil }
            last.text += append.text
            last.streaming = append.streaming
            last.status = append.status
            current[current.count - 1] = last
            return current
        }
        guard let lines else { return old }
        guard let after else { return lines }
        guard let old, let index = old.lastIndex(where: { $0.id == after }) else { return nil }
        return Array(old[...index]) + lines
    }

    /// The phone still has the conversation up to the finished message `id`: what came after, or nil when the Mac does
    /// not have that message (any more) as a finished one, and sends it whole.
    static func resume(_ lines: [ChatLine], from id: String?) -> (after: String, lines: [ChatLine])? {
        guard let id, let index = lines.lastIndex(where: { $0.id == id }), !lines[index].streaming else { return nil }
        return (id, Array(lines[(index + 1)...]))
    }

    /// The message a phone names to resume from: its last one that is finished.
    static func resumePoint(_ lines: [ChatLine]?) -> String? {
        lines?.last { !$0.streaming }?.id
    }
}

/// New text at the end of a streaming `TimelineEntry`: `text` appends after the first `at` Unicode scalars of entry `id`.
struct TimelineAppend: Codable, Equatable, Sendable {
    var id: String
    var at: Int
    var text: String
    var clipped: Bool? = nil
}

/// How the open session's conversation travels after the first answer to `watch`: only the entries after the last one
/// both sides still have alike (or a small `TimelineAppend` when only the last entry grew). The phone puts them after
/// that entry; when it does not have it (it missed an update), it asks for the whole conversation once.
enum TimelineDelta {
    /// What to send to move a phone that has `old` to `new`: the entry to put the rest after (nil: send `new` whole).
    static func delta(from old: [TimelineEntry], to new: [TimelineEntry]) -> (after: String?, entries: [TimelineEntry]) {
        guard let first = new.first, let start = old.firstIndex(where: { $0.id == first.id }) else { return (nil, new) }
        var shared = 0
        while shared < new.count, start + shared < old.count, old[start + shared] == new[shared] { shared += 1 }
        guard shared > 0 else { return (nil, new) }
        return (new[shared - 1].id, Array(new[shared...]))
    }

    /// Only the last entry changed, and only by characters appended to `text` (and optionally `clipped`).
    static func append(from old: [TimelineEntry], to new: [TimelineEntry]) -> TimelineAppend? {
        guard old.count == new.count, let before = old.last, let after = new.last, before.id == after.id,
              old.dropLast() == new.dropLast(), before.kind == after.kind, before.detail == after.detail,
              before.date == after.date, before.failed == after.failed, before.output == after.output else { return nil }
        let had = before.text.unicodeScalars, has = after.text.unicodeScalars
        guard has.count > had.count, has.starts(with: had) else { return nil }
        var added = String.UnicodeScalarView()
        added.append(contentsOf: has.dropFirst(had.count))
        return TimelineAppend(id: after.id, at: had.count, text: String(added), clipped: after.clipped)
    }

    /// Applies an incremental `TimelineAppend` to the phone's conversation; nil on mismatch (phone re-syncs).
    static func applyAppend(_ append: TimelineAppend, to old: [TimelineEntry]?) -> [TimelineEntry]? {
        guard var current = old, var last = current.last, last.id == append.id,
              last.text.unicodeScalars.count == append.at else { return nil }
        last.text += append.text
        last.clipped = append.clipped
        current[current.count - 1] = last
        return current
    }

    /// The phone's conversation after an update; nil when it lacks the entry the update builds on (ask for all of it).
    static func apply(_ entries: [TimelineEntry], after: String?, to old: [TimelineEntry]?, limit: Int = 400) -> [TimelineEntry]? {
        guard let after else { return entries }
        guard let old, let index = old.lastIndex(where: { $0.id == after }) else { return nil }
        return Array((Array(old[...index]) + entries).suffix(limit))
    }
}

/// Incremental session list diffs over a subscribed connection (`CompanionFeature.sessionDeltas`): sends only sessions
/// that were added or changed, plus removed IDs and an optional order vector when ordering changed.
enum SessionListDelta {
    enum Change: Equatable, Sendable {
        case same
        case full([SessionDigest])
        case delta(changed: [SessionDigest], removed: [String], order: [String]?)
    }

    static func change(from old: [SessionDigest]?, to new: [SessionDigest]) -> Change {
        guard let old else { return .full(new) }
        if old == new { return .same }
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Set(new.map(\.id))
        let changed = new.filter { oldByID[$0.id] != $0 }
        let removed = old.map(\.id).filter { !newIDs.contains($0) }
        // If most sessions changed (or the list became empty), a full snapshot is simpler and just as small.
        if new.isEmpty || changed.count * 2 >= new.count {
            return .full(new)
        }
        let naturalOrder = old.map(\.id).filter { newIDs.contains($0) } + new.map(\.id).filter { oldByID[$0] == nil }
        let newOrder = new.map(\.id)
        let order = naturalOrder == newOrder ? nil : newOrder
        return .delta(changed: changed, removed: removed, order: order)
    }

    static func apply(changed: [SessionDigest], removed: [String], order: [String]?, to old: [SessionDigest]?) -> [SessionDigest]? {
        guard let old else { return nil }
        let removedSet = Set(removed)
        var byID = Dictionary(changed.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var next: [SessionDigest] = []
        next.reserveCapacity(old.count + changed.count)
        for session in old where !removedSet.contains(session.id) {
            if let updated = byID.removeValue(forKey: session.id) {
                next.append(updated)
            } else {
                next.append(session)
            }
        }
        // Append newly added sessions in the order they arrived in `changed`.
        for session in changed where byID[session.id] != nil {
            byID.removeValue(forKey: session.id)
            next.append(session)
        }
        if let order {
            let map = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            guard map.count == order.count else { return nil }
            var reordered: [SessionDigest] = []
            reordered.reserveCapacity(order.count)
            for id in order {
                guard let session = map[id] else { return nil }
                reordered.append(session)
            }
            return reordered
        }
        return next
    }
}
