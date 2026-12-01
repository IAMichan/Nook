import Foundation

// The Agents tab on the phone does what the Mac's Agents tab does (`CompanionFeature.agentsTab`): the row and header
// menus (pin, settle, mark unread, fork, retry, restart the agent, a new title, delete), the list's shelves (Pinned,
// Working, Snoozed, Settled), "Always allow", several questions at once with multi-select, the composer's effort, mode
// and model, the messages in line, and a new session with its effort, access, title, base branch and files. Everything
// goes through the Mac's own functions; the Mac lists per session what applies (`SessionDigest.actions`), so the phone
// offers exactly what works and an older phone ignores what it does not know. Foundation only, so the rules are tested
// on Linux.

/// One question of an agent's ask, as the Mac's question card shows it (`RunQuestionPanel`).
struct SessionQuestion: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// The short label over it ("Approach"); empty when the agent gave none.
    var header: String
    var question: String
    var options: [String]
    /// A preview per option (a mock-up or code), empty for one without; nil when no option has one.
    var previews: [String]? = nil
    /// Several options may be picked.
    var multiSelect: Bool
    /// Your own words are taken besides the options.
    var allowsOther: Bool
}

/// The composer's choices for the next turns of a session, as the Mac's model picker offers them. Each list holds the
/// choice's id and its name as the Mac shows it; an empty list (or nil) means there is nothing to change.
struct SessionControls: Codable, Equatable, Sendable {
    /// The reasoning effort chosen now ("" the agent's default) and the levels its model offers, "" first.
    var effort: String? = nil
    var efforts: [LaunchOptions.Model]? = nil
    /// "agent" or "plan"; nil when the agent has no plan mode.
    var mode: String? = nil
    /// The model chosen now and the ones it can switch to (only the session's own agent and account: another agent
    /// moves the session, which is done on the Mac).
    var model: String? = nil
    var models: [LaunchOptions.Model]? = nil
    /// The access chosen now (a `PermissionPolicy` raw value) and the levels a phone may switch to, as the access menu at
    /// the foot of the Mac's model picker offers them: never above "allow edits" (the one chosen now is listed too, so
    /// the phone can say it). Nil from an older Mac and for an agent with one access level.
    var access: String? = nil
    var accesses: [LaunchOptions.Model]? = nil
}

/// Where a session sits in the Mac's Agents list (`InboxLayout.sections` on the Mac), so the phone draws the same list:
/// the section (`pinned`, `active`, `working`, `snoozed` or `settled`, an `InboxSection.Kind`), its place from the top of
/// the whole list, how far it is nested under the session it was started from (a sub-thread: 1 or 2), and whether the
/// Mac groups its Active sessions by project ("Group by project" in its view menu).
struct SessionListPlace: Codable, Equatable, Sendable {
    var shelf: String
    var rank: Int
    var depth: Int? = nil
    var grouped: Bool? = nil
}

/// A message that waits in line for after the turn (`MessageQueue` on the Mac).
struct QueuedDigest: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var text: String

    /// How much of one queued message travels: enough to recognise it.
    static let limit = 240
}

/// What a decision on an approval can be besides allow and deny (`CompanionRequest.decision`).
enum ApprovalChoice: String, Codable, Sendable {
    /// Allow it and remember it: the agent (or Nook) stops asking for what is like it.
    case always
}

/// The shelves of the Mac's Agents list (`InboxLayout.sections`), as the phone puts a session on one. What needs you is
/// never folded away: it stays on top, as on the Mac ("What waits for you is never hidden").
enum SessionShelf: String, CaseIterable, Sendable {
    /// `done`: finished since you last looked (`attention` "ready"), the Mac's green "Ready" rows, on the phone only.
    case needsYou, pinned, working, done, active, snoozed, settled

    /// The shelf of `session`. `showWorking`: sessions that work and need nothing from you get a shelf of their own, as
    /// the Mac's "Show working" does; off, they stay among the others.
    static func of(_ session: SessionDigest, showWorking: Bool, now: Double = Date().timeIntervalSince1970) -> SessionShelf {
        let needs = needsYou(session)
        if needs { return .needsYou }
        if session.pinned == true { return .pinned }
        if session.settled == true { return .settled }
        if let until = session.snoozedUntil, until > now { return .snoozed }
        if showWorking, session.attention == "working" { return .working }
        return .active
    }

    /// The shelf of `session` in the phone's Agents list, which reads top-down as what happens and what is left to do:
    /// what needs you, then every session at work (also a pinned, settled or snoozed one, so work in progress is never
    /// tucked away), then what finished since you last looked (the Mac's green "Ready", news until you open it, read it
    /// or settle it), then the Mac's shelves for the rest. The iPhone and the Tauri/Android companion (`phoneShelf`)
    /// share this rule.
    static func onPhone(_ session: SessionDigest, now: Double = Date().timeIntervalSince1970) -> SessionShelf {
        if needsYou(session) { return .needsYou }
        if session.attention == "working" { return .working }
        if session.attention == "ready", session.settled != true { return .done }
        return of(session, showWorking: false, now: now)
    }

    /// An approval or a question waits, or the session stopped on something only you can resolve.
    static func needsYou(_ session: SessionDigest) -> Bool {
        !session.items.isEmpty || ["approval", "input", "failed", "limited"].contains(session.attention)
    }

    /// The sessions on each shelf, newest first within it.
    static func place(_ sessions: [SessionDigest], showWorking: Bool,
                      now: Double = Date().timeIntervalSince1970) -> [SessionShelf: [SessionDigest]] {
        var shelves: [SessionShelf: [SessionDigest]] = [:]
        for session in sessions.sorted(by: { $0.updated > $1.updated }) {
            shelves[of(session, showWorking: showWorking, now: now), default: []].append(session)
        }
        return shelves
    }
}

/// The row and header menus of a session, in the Mac's order (`AgentInboxList.contextMenu`,
/// `AgentRunPanel.sessionActions`), from the actions the Mac lists for it. One place, so the iPhone and the Tauri
/// companion show the same menu.
enum SessionMenu {
    /// A row's long press, as the Mac's row menu: rename, pin, settle, snooze, then fork, restart and mark unread, then
    /// archive and delete. Snooze shows as one submenu (`snoozeHour` stands for it).
    static let row: [SessionAction] = [.rename, .pin, .unpin, .settle, .reopen, .unsnooze, .snoozeHour,
                                       .fork, .restartAgent, .markRead, .markUnread, .mainThreadOn, .mainThreadOff,
                                       .archive, .delete, .end]

    /// The session's own header, as the Mac's: retry and settle first, then rename, a new title, fork and restart, then
    /// pin, snooze and mark unread, then archive and delete.
    static let header: [SessionAction] = [.retry, .settle, .reopen, .rename, .regenerateTitle, .fork, .restartAgent,
                                          .mainThreadOn, .mainThreadOff, .pin, .unpin, .unsnooze, .snoozeHour, .markRead, .markUnread,
                                          .archive, .delete, .end]

    /// The actions of `order` the session offers, in that order. `deleteWithWorktree` rides with `delete` (a choice in
    /// its confirmation), the snooze moments with `snoozeHour`.
    static func items(_ order: [SessionAction], offered names: [String]?) -> [SessionAction] {
        let offered = Set((names ?? []).compactMap(SessionAction.init(rawValue:)))
        return order.filter(offered.contains)
    }

    /// Whether the action changes nothing you cannot get back: archive and delete ask first.
    static func confirms(_ action: SessionAction) -> Bool {
        action == .delete || action == .deleteWithWorktree || action == .end
    }
}

/// A session row's swipes on the phone, the Mac's row buttons under the pointer (snooze, pin, settle) as the Chats list
/// swipes: one rule for the iPhone (`SessionSwipes`) and the Tauri/Android companion (`sessionSwipes`).
enum SessionSwipeRule {
    /// To the left, outermost (the full swipe) first: Settle or Reopen, Pin or Unpin, Snooze or wake. Without any of
    /// them (an older Mac, an agent outside Nook) Archive or End, as before.
    static func left(_ actions: [SessionAction]) -> [SessionAction] {
        let offered = Set(actions)
        let pick: ([SessionAction]) -> SessionAction? = { $0.first(where: offered.contains) }
        let mac = [pick([.settle, .reopen]), pick([.unpin, .pin]), pick([.unsnooze, .snoozeHour])].compactMap { $0 }
        return mac.isEmpty ? [pick([.archive]), pick([.end])].compactMap { $0 } : mac
    }

    /// To the right: read when it reads as done, else unread; nil when the Mac lists neither.
    static func right(_ actions: [SessionAction]) -> SessionAction? {
        actions.contains(.markRead) ? .markRead : actions.contains(.markUnread) ? .markUnread : nil
    }

    /// Whether a full swipe may run `action` by itself: settling and reopening (undone in one tap), and Archive or End
    /// where they are the only way left. Never Pin or Snooze.
    static func fullSwipes(_ action: SessionAction) -> Bool {
        [.settle, .reopen, .archive, .end].contains(action)
    }
}

/// The answers to an ask with several questions, as the phone collects them and the Mac checks them
/// (`CompanionRequest.answers`).
enum SessionAnswers {
    /// The most one answer may hold, as a message.
    static let limit = 2_000

    /// The answers as the Mac takes them: one entry per question, each answer one of its options or (where it takes
    /// them) your own words, a single answer where only one may be picked. Nil when one is missing or not allowed.
    static func validated(_ answers: [String: [String]]?, for questions: [SessionQuestion]) -> [String: [String]]? {
        guard let answers, !questions.isEmpty else { return nil }
        var result: [String: [String]] = [:]
        for question in questions {
            let picked = (answers[question.id] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !picked.isEmpty, picked.count == Set(picked).count else { return nil }
            if !question.multiSelect, picked.count > 1 { return nil }
            for answer in picked {
                guard answer.count <= limit else { return nil }
                if !question.options.contains(answer), !question.allowsOther { return nil }
            }
            result[question.id] = picked
        }
        return result
    }

    /// Toggles `option` in what is picked for a question: added or taken out where several may be picked, the only
    /// answer otherwise.
    static func toggle(_ option: String, in picked: [String], multiSelect: Bool) -> [String] {
        guard multiSelect else { return [option] }
        return picked.contains(option) ? picked.filter { $0 != option } : picked + [option]
    }
}

/// A session related to another one (`SessionDigest.lineage`), as one row of the Mac's Lineage control.
struct LineageDigest: Codable, Equatable, Identifiable, Sendable {
    /// How it relates to the session that lists it.
    enum Role: String, Codable, Sendable {
        /// The session that delegated this one, or that this one was forked or compared from.
        case parentAgent, parentThread
        case fork, comparison, subThread, sideChat
    }

    /// Where it is in its work, as the control's rows say it.
    enum Status: String, Codable, Sendable {
        case working, approval, question, done, failed, stopped

        /// It still works or waits for you.
        var isLive: Bool { self == .working || self == .approval || self == .question }
        /// It waits for you: the amber of every list.
        var needsYou: Bool { self == .approval || self == .question }
    }

    var id: String
    var title: String
    var role: Role
    var status: Status
    /// A delegated task that ended: under "Previous agents", folded, on the Mac.
    var previous: Bool? = nil

    /// At most this many travel with one session; the newest are kept.
    static let limit = 20
}

extension QueuedDigest {
    /// A queued message as it travels: its words cut at `limit`.
    static func clipped(id: String, text: String) -> QueuedDigest {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return QueuedDigest(id: id, text: clean.count > limit ? String(clean.prefix(limit)) + "…" : clean)
    }
}

extension SessionAction {
    /// The actions that came with the Agents tab (`CompanionFeature.agentsTab`): a Mac lists them only with that feature.
    static let agentsTab: Set<SessionAction> = [.pin, .unpin, .settle, .reopen, .markRead, .markUnread, .fork, .retry, .restartAgent,
                                                 .regenerateTitle, .delete, .deleteWithWorktree, .setEffort, .setMode,
                                                 .setModel, .setAccess, .unqueue, .editQueued, .moveQueued, .sendQueuedNow]
}
