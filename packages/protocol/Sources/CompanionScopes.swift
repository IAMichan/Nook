import Foundation

// What a paired phone may do (docs/COMPANION.md, "What a phone may do"). Chosen on the Mac when it pairs and editable
// later in Settings › Devices; a phone paired before scopes existed may do everything, as before.
//
// Every request needs one scope or none (`CompanionScopes.table`, one entry per op; a test fails when an op has none).
// The Mac refuses a request outside the phone's scopes, leaves out of every answer what the phone may not see, and lists
// only the features the phone may use, so the phone hides the rest. Scopes are stored by name: a name this build does
// not know (from a newer Nook) is ignored.

enum CompanionScope: String, Codable, CaseIterable, Sendable {
    /// See the sessions, their conversations, the home and the usage.
    case read
    /// Allow or deny approvals and answer questions.
    case approve
    /// Start sessions, send them messages, stop and manage them.
    case operate
    /// The Chats tab: read chats, answer the ones Nook can answer, mark them read or unread.
    case chats
    /// Play, pause and skip what plays on the Mac.
    case music
    /// Chat with Nook itself.
    case nookChat
    /// Opt-in: approve high-risk tool/command/MCP/browser requests, use full agent permission modes, run Nook plans,
    /// and send mail drafts from this phone. Off by default.
    case fullControl

    /// The default scopes granted to new pairings and legacy pairings before scopes existed (`fullControl` is opt-in).
    static let standard: Set<CompanionScope> = [.read, .approve, .operate, .chats, .music, .nookChat]
}

enum CompanionScopes {
    /// What one op needs.
    enum Requirement: Equatable, Sendable {
        /// Keeping the connection and the phone's own registrations: always allowed, or nothing works at all.
        case always
        case scope(CompanionScope)
    }

    /// The one table of what each op needs. Every `CompanionOp` has an entry (`CompanionScopesTests`).
    static let table: [CompanionOp: Requirement] = [
        .hello: .always, .list: .always, .subscribe: .always, .ping: .always,
        .register: .always, .unregister: .always, .liveActivity: .always, .requestUpdate: .always, .bindKey: .always,
        // Only a computer paired as a machine gets an answer (checked where they are handled, `PairedDevice.machine`).
        .machine: .always, .tunnel: .always,
        .timeline: .scope(.read), .home: .scope(.read), .usage: .scope(.read), .watch: .scope(.read), .diff: .scope(.read),
        .pulls: .scope(.read), .pull: .scope(.read), .issues: .scope(.read), .history: .scope(.read), .entry: .scope(.read),
        .decide: .scope(.approve), .answer: .scope(.approve),
        .send: .scope(.operate), .stop: .scope(.operate), .options: .scope(.operate), .start: .scope(.operate),
        .manage: .scope(.operate),
        // Reviewing, merging and working on a pull request act for you, as sending and starting do.
        .pullAct: .scope(.operate), .pullWork: .scope(.operate),
        // Installing restarts Nook on the Mac and stops what its agents do, so it needs the same right as stopping them.
        .installUpdate: .scope(.operate),
        // The notification settings: what they are is part of what the phone reads; changing them, for every paired
        // phone, acts for you as managing a session does.
        .notifySettings: .scope(.read), .notifySet: .scope(.operate),
        // What a project holds goes further than a session's own changes.
        .terminals: .scope(.operate), .files: .scope(.operate), .fileData: .scope(.operate),
        // A dev server's page can change data (a form, an API call), as the session's own work does.
        .servers: .scope(.operate), .preview: .scope(.operate),
        .inbox: .scope(.chats), .inboxChat: .scope(.chats), .inboxSend: .scope(.chats), .inboxMark: .scope(.chats),
        .watchChat: .scope(.chats), .avatars: .scope(.chats),
        .inboxAct: .scope(.chats), .inboxOlder: .scope(.chats), .inboxMedia: .scope(.chats), .inboxInfo: .scope(.chats),
        .inboxSearch: .scope(.chats),
        .music: .scope(.music),
        .chats: .scope(.nookChat), .chat: .scope(.nookChat), .ask: .scope(.nookChat), .chatStop: .scope(.nookChat),
        .watchConversation: .scope(.nookChat), .chatAct: .scope(.nookChat), .chatSearch: .scope(.nookChat),
        // Approving a Nook plan or sending a mail draft also requires `approve` and `fullControl` where checked by the Mac.
        .chatConfirm: .scope(.nookChat),
        // Nook's composer choices are part of chatting with Nook; changing them also needs *operate*, which the Mac
        // checks in the handler (`CompanionServer.setNookComposer`).
        .nookComposer: .scope(.nookChat), .nookComposerSet: .scope(.nookChat),
        // Running what Nook offers acts for you (an agent started, a reminder made), as managing a session does.
        .suggestionAct: .scope(.operate),
        // A branch's state is part of reading a session; committing, pushing and opening a pull request act for you.
        .git: .scope(.read), .gitAct: .scope(.operate),
        // Scheduled tasks: reading the list; running, pausing or deleting one acts for you.
        .tasks: .scope(.read), .taskAct: .scope(.operate),
    ]

    /// The scope each `CompanionFeature` belongs to; a feature not listed is about the connection and always offered.
    static let featureScopes: [String: CompanionScope] = [
        CompanionFeature.start: .operate, CompanionFeature.manage: .operate, CompanionFeature.workspace: .operate, CompanionFeature.steer: .operate,
        CompanionFeature.images: .operate, CompanionFeature.liveTimeline: .read, CompanionFeature.resume: .read, CompanionFeature.diff: .read,
        CompanionFeature.timeline: .read, CompanionFeature.home: .read, CompanionFeature.usage: .read,
        CompanionFeature.liveActivity: .read, CompanionFeature.liveRelayActivity: .read, CompanionFeature.sessionDeltas: .read,
        CompanionFeature.pullRequests: .read, CompanionFeature.attachments: .operate,
        CompanionFeature.history: .read, CompanionFeature.filePreview: .operate, CompanionFeature.fullTranscript: .read,
        CompanionFeature.chat: .nookChat, CompanionFeature.music: .music, CompanionFeature.inbox: .chats,
        CompanionFeature.liveChats: .chats, CompanionFeature.avatars: .chats, CompanionFeature.appIcons: .chats, CompanionFeature.chatActions: .chats, CompanionFeature.pullActions: .read, CompanionFeature.issues: .read, CompanionFeature.notifySettings: .read,
        CompanionFeature.liveConversation: .nookChat, CompanionFeature.nookChats: .nookChat, CompanionFeature.actionCards: .nookChat,
        CompanionFeature.nookComposer: .nookChat, CompanionFeature.actionSuggestions: .operate,
        CompanionFeature.gitQuick: .operate, CompanionFeature.scheduledTasks: .read, CompanionFeature.preview: .operate,
        CompanionFeature.fullControl: .fullControl,
    ]

    /// Whether `granted` allows `op`. An op missing from the table is refused: a new op must be given its scope.
    static func allows(_ op: CompanionOp, granted: Set<CompanionScope>) -> Bool {
        switch table[op] {
        case .always?: return true
        case .scope(let scope)?: return granted.contains(scope)
        case nil: return false
        }
    }

    /// Scopes from stored names; names this build does not know are dropped. Nil (a device paired before scopes) gets
    /// `CompanionScope.standard` (`fullControl` stays opt-in).
    static func parse(_ names: [String]?) -> Set<CompanionScope> {
        guard let names else { return CompanionScope.standard }
        return Set(names.compactMap(CompanionScope.init(rawValue:)))
    }

    /// Names to store or send, in a stable order.
    static func names(_ scopes: Set<CompanionScope>) -> [String] {
        CompanionScope.allCases.filter(scopes.contains).map(\.rawValue)
    }

    /// An answer as a phone with `granted` may see it: what it may not see left out, only the features it may use, and
    /// its scopes added to answers that list features (so the phone knows what to hide).
    static func redact(_ response: CompanionResponse, granted: Set<CompanionScope>) -> CompanionResponse {
        var response = response
        if !granted.contains(.read) {
            response.sessions = response.sessions.map { _ in [] }
            response.sessionsChanged = nil
            response.sessionsRemoved = nil
            response.sessionsOrder = nil
            response.timeline = nil
            response.timelineAppend = nil
            response.entryText = nil
            response.home = nil
            response.usage = nil
            response.pulls = nil
            response.issues = nil
            response.pull = nil
            response.notify = nil
            response.cursor = nil
        }
        if !granted.contains(.operate) {
            response.launch = nil
            response.terminals = nil
            response.folder = nil
            response.fileChunk = nil
            response.servers = nil
            response.preview = nil
        }
        if !granted.contains(.chats) {
            response.inbox = nil
            response.inboxLines = nil
            response.inboxTyping = nil
            response.inboxChat = nil
            response.avatars = nil
            response.inboxMedia = nil
            response.inboxInfo = nil
            response.inboxBefore = nil
            response.inboxMore = nil
            response.inboxFound = nil
        }
        if !granted.contains(.nookChat) {
            response.conversations = nil
            response.messages = nil
            response.messagesConversation = nil
            response.messagesAfter = nil
            response.messageAppend = nil
            response.conversationsFound = nil
            response.conversationsArchived = nil
            response.nookComposer = nil
        }
        if let features = response.features {
            response.features = features.filter { featureScopes[$0].map(granted.contains) ?? true }
            response.scopes = names(granted)
        }
        return response
    }
}

extension PairedDevice {
    /// What this phone may do; `CompanionScope.standard` for a phone paired before scopes existed.
    var grantedScopes: Set<CompanionScope> { CompanionScopes.parse(scopes) }
}
