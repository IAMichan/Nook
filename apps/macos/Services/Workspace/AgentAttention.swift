import Foundation

// What needs you in the Agents list, derived in one place: the list, the notch
// and the notifications read the same answer. Foundation only, so tests can use it independently.

/// How urgently a session asks for you. Lower raw value = more urgent; the list sorts on it.
enum AgentAttention: Int, Comparable, Sendable {
    /// A tool or command waits for your approval.
    case approval
    /// The agent asked a question and waits for your answer.
    case input
    case failed
    /// Stopped by a usage limit; it goes on at the reset, or when you do.
    case limited
    case working
    /// Done since you last looked.
    case ready
    case idle
    /// Marked finished, snoozed or stopped: out of the way.
    case finished

    static func < (lhs: AgentAttention, rhs: AgentAttention) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Something only you can unblock.
    var needsYou: Bool { self == .approval || self == .input }

    struct Input: Equatable, Sendable {
        var status: RunStatus
        var pendingApprovals = 0
        var pendingQuestions = 0
        var limitedAt: Date?
        /// Finished after you last opened it (only read for a finished turn, or Nook's own summary).
        var unseen = false
        /// Marked finished by you, or snoozed.
        var settled = false
        /// The turn ended, but subagents it started still work in the background.
        var subagentsWorking = false
        /// The turn ended, but sub-threads it delegated (`DelegatedTask.workingSubThreads`) still work: it is busy through them.
        var subThreadsWorking = 0
        /// The running turn is a summary Nook sends on its own (idle or size compaction): it asks nothing of you.
        var quietTurn = false
    }

    /// Approval beats question beats everything else. A pending request wins over `settled`: what waits for you is never
    /// hidden, and a snoozed session wakes when something needs you.
    static func resolve(_ input: Input) -> AgentAttention {
        // Nook's own summary leaves the session as it was (idle): it does not jump up to the busy ones while it runs.
        if input.quietTurn && input.status.isActive && input.status != .waitingApproval {
            var input = input
            input.status = .completed
            input.quietTurn = false
            return resolve(input)
        }
        if input.pendingApprovals > 0 || input.status == .waitingApproval { return .approval }
        if input.pendingQuestions > 0 && input.status.isActive { return .input }
        if input.settled && !input.status.isActive { return .finished }
        switch input.status {
        case .preparing, .running: return .working
        case .waitingApproval: return .approval
        case .failed: return input.limitedAt != nil ? .limited : .failed
        case .completed:
            return input.subagentsWorking || input.subThreadsWorking > 0 ? .working : (input.unseen ? .ready : .idle)
        case .stopped: return .finished
        }
    }
}

/// Fires a notification once per session and state, not once per event. A state that is
/// left and entered again fires again.
struct AttentionLedger: Sendable {
    private var last: [String: String] = [:]

    /// True the first time `state` is seen for `id` since it last changed.
    mutating func shouldNotify(id: String, state: AgentAttention, turn: Int = 0) -> Bool {
        guard state.needsYou || state == .ready || state == .failed || state == .limited else {
            last[id] = nil
            return false
        }
        let key = "\(turn):\(state.rawValue)"
        if last[id] == key { return false }
        last[id] = key
        return true
    }

    mutating func forget(_ id: String) { last[id] = nil }
}

/// Snooze: a session out of the way until a time, back earlier when something needs you.
enum SnoozePolicy {
    /// Still hidden at `now`? A snooze ends at its time, or earlier when the session needs you, failed, or finished
    /// something after the snooze began. A usage limit wakes it too, unless the limit was there already when you snoozed
    /// (`limitedAt` before `since`): that is what "until the limit resets" is for.
    static func isSnoozed(until: Date?, since: Date?, attention: AgentAttention, finishedAt: Date?, limitedAt: Date? = nil,
                          now: Date = Date()) -> Bool {
        guard let until, until > now else { return false }
        if attention == .limited {
            guard let limitedAt, let since, limitedAt <= since else { return false }
        }
        if attention.needsYou || attention == .failed { return false }
        if let since, let finishedAt, finishedAt > since, attention == .ready { return false }
        return true
    }

    /// "Until needed": a snooze without a time. It is saved as this far-off end, so everything that asks "snoozed until
    /// later than now?" (the list, the phone, restarts, token savings) treats it as snoozed, and it ends when the session
    /// needs you again: a question or an approval, or a turn that finished or failed (`liftsUntilNeeded`).
    static let untilNeeded = Date(timeIntervalSince1970: 4_102_444_800)

    /// A snooze that lasts until the session needs you, not until a time.
    static func isUntilNeeded(_ until: Date?) -> Bool {
        guard let until else { return false }
        return until >= untilNeeded
    }

    /// Should an "until needed" snooze end now? A timed snooze only steps aside while the session needs you and hides it
    /// again after (`isSnoozed`); this one is over the first time the session needs you, so it never hides it again.
    static func liftsUntilNeeded(until: Date?, since: Date?, attention: AgentAttention, finishedAt: Date?,
                                 limitedAt: Date? = nil, now: Date = Date()) -> Bool {
        guard isUntilNeeded(until) else { return false }
        return !isSnoozed(until: until, since: since, attention: attention, finishedAt: finishedAt, limitedAt: limitedAt, now: now)
    }

    /// The end of "until the usage limit resets": the session's reset time, while a limit stopped it and that time is
    /// still ahead. Nil when no limit holds it or Nook does not know when it resets.
    static func limitResetEnd(limitedAt: Date?, resetAt: Date?, now: Date = Date()) -> Date? {
        guard limitedAt != nil, let resetAt, resetAt > now else { return nil }
        return resetAt
    }

    /// The longest custom snooze: a month. Anything longer is settling, not snoozing.
    static let maxCustom: TimeInterval = 31 * 24 * 3600

    /// A custom end, from a moment you picked: nil when it is not ahead of `now`, pulled in to `maxCustom`.
    static func customEnd(_ date: Date, now: Date = Date()) -> Date? {
        guard date > now.addingTimeInterval(30) else { return nil }
        return min(date, now.addingTimeInterval(maxCustom))
    }

    /// A custom end, from a duration (`amount` of `unit`).
    static func customEnd(amount: Int, unit: DurationUnit, now: Date = Date()) -> Date? {
        guard amount > 0 else { return nil }
        return customEnd(now.addingTimeInterval(TimeInterval(amount) * unit.seconds), now: now)
    }

    enum DurationUnit: String, CaseIterable, Sendable {
        case minutes, hours, days
        var seconds: TimeInterval {
            switch self {
            case .minutes: return 60
            case .hours: return 3600
            case .days: return 86_400
            }
        }
    }

    /// The snooze choices an agent's tool names (the workspace bridge): an hour, this evening (18:00, or tomorrow when it
    /// is later), tomorrow morning (09:00). Each is one of the snooze options (`SnoozeOption`), the same ones the menus of
    /// sessions and chats offer.
    enum Choice: String, CaseIterable, Sendable {
        case hour, evening, tomorrow

        /// The option this choice is.
        var option: SnoozeOption {
            switch self {
            case .hour: return .duration(minutes: 60)
            case .evening: return .time(.today, hour: 18)
            case .tomorrow: return .time(.tomorrow, hour: 9)
            }
        }

        func end(from now: Date, calendar: Calendar = .current) -> Date {
            if let end = option.end(from: now, calendar: calendar) { return end }
            // This evening, asked later than that: tomorrow evening.
            return SnoozeOption.time(.tomorrow, hour: 18).end(from: now, calendar: calendar) ?? now.addingTimeInterval(3600)
        }
    }
}

/// What a restart stopped while a session waited on it after its turn (`WorkspaceRun.cutBackgroundWork`).
struct CutBackgroundWork: Codable, Equatable, Sendable {
    /// What each piece of work was, as its row named it.
    var labels: [String]
    /// When Nook quit.
    var at: Date
}

/// One choice of the snooze menu, set in Settings › Sessions › Snooze options: a duration ("3 hours") or a
/// time on a day ("21:00 tomorrow", "09:00 Monday"). A weekday means the next one after today; a today option hides once
/// its time has passed. The menus list them soonest first.
struct SnoozeOption: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case duration, time }

    /// The day of a time option. A weekday is the next one after today, so "Monday" on a Monday is a week ahead.
    enum Day: String, Codable, CaseIterable, Sendable {
        case today, tomorrow, monday, tuesday, wednesday, thursday, friday, saturday, sunday

        /// `Calendar`'s weekday number (Sunday 1 … Saturday 7); nil for today and tomorrow.
        var weekday: Int? {
            switch self {
            case .today, .tomorrow: return nil
            case .sunday: return 1
            case .monday: return 2
            case .tuesday: return 3
            case .wednesday: return 4
            case .thursday: return 5
            case .friday: return 6
            case .saturday: return 7
            }
        }
    }

    var kind: Kind
    /// A duration's length in minutes.
    var minutes: Int = 60
    /// A time option's day and clock time.
    var day: Day = .tomorrow
    var hour: Int = 9
    var minute: Int = 0

    var id: String {
        switch kind {
        case .duration: return "d\(minutes)"
        case .time: return "t-\(day.rawValue)-\(hour)-\(minute)"
        }
    }

    static func duration(minutes: Int) -> SnoozeOption { SnoozeOption(kind: .duration, minutes: minutes) }
    static func time(_ day: Day, hour: Int, minute: Int = 0) -> SnoozeOption {
        SnoozeOption(kind: .time, day: day, hour: hour, minute: minute)
    }

    /// What the menu offered before the options could be set: an hour, this evening, tomorrow morning.
    static let defaults: [SnoozeOption] = [.duration(minutes: 60), .time(.today, hour: 18), .time(.tomorrow, hour: 9)]
    /// The longest duration an option can hold: a month, as a custom snooze (`SnoozePolicy.maxCustom`).
    static let maxMinutes = Int(SnoozePolicy.maxCustom / 60)
    /// How many options the menu holds at most.
    static let maxCount = 8

    /// When the snooze ends if chosen at `now`; nil for a today option whose time has passed (the menu hides it).
    func end(from now: Date, calendar: Calendar = .current) -> Date? {
        switch kind {
        case .duration:
            guard minutes > 0 else { return nil }
            return now.addingTimeInterval(TimeInterval(min(minutes, Self.maxMinutes)) * 60)
        case .time:
            let start = calendar.startOfDay(for: now)
            let date: Date?
            switch day {
            case .today:
                date = start
            case .tomorrow:
                date = calendar.date(byAdding: .day, value: 1, to: start)
            default:
                let today = calendar.component(.weekday, from: now)
                let ahead = ((day.weekday ?? today) - today + 7) % 7
                date = calendar.date(byAdding: .day, value: ahead == 0 ? 7 : ahead, to: start)
            }
            guard let date, let end = calendar.date(bySettingHour: min(max(hour, 0), 23), minute: min(max(minute, 0), 59),
                                                    second: 0, of: date), end > now else { return nil }
            return end
        }
    }

    /// The options the menu shows at `now`: the ones still ahead, soonest first, each end once.
    static func menu(_ options: [SnoozeOption], now: Date, calendar: Calendar = .current) -> [(option: SnoozeOption, end: Date)] {
        var seen = Set<Date>()
        return options.compactMap { option in option.end(from: now, calendar: calendar).map { (option, $0) } }
            .sorted { $0.1 < $1.1 }
            .filter { seen.insert($0.1).inserted }
    }

    /// The options as saved: valid ones only, each once, at most `maxCount`; none left falls back to the defaults.
    static func cleaned(_ options: [SnoozeOption]) -> [SnoozeOption] {
        var seen = Set<String>()
        let valid = options.filter { option in
            switch option.kind {
            case .duration: return (1...maxMinutes).contains(option.minutes)
            case .time: return (0...23).contains(option.hour) && (0...59).contains(option.minute)
            }
        }
        .filter { seen.insert($0.id).inserted }
        return valid.isEmpty ? defaults : Array(valid.prefix(maxCount))
    }
}

/// Goes on with a session that a restart cut off: one "Continue where you left off.",
/// chained at most `limit` times within `loopWindow` so a session that keeps crashing Nook does not loop.
enum RestartContinuation {
    /// On unless you turned it off: a session Nook cut off goes on by itself instead of waiting for you to press Go on.
    static let enabledByDefault = true
    static let limit = 3
    /// What the agent reads. A restart can cut a turn off after a command ran but before its result reached the agent
    /// (or Nook), so it is told to look before it repeats anything that changes state.
    static let message = "Continue where you left off. Nook restarted while you were working, so check the current state "
        + "first (files, git status, what is still running) and do not repeat a step that changes something unless you are "
        + "sure it did not finish."

    /// Should this run get the continue message after Nook started?
    /// A session your quit stopped (`stoppedByQuit`) goes on the next time you open Nook, however long that took. Any other
    /// only when it was cut off just now: one that sat interrupted for a day is yours to pick up.
    static let maxAge: TimeInterval = 30 * 60
    /// Continuations count towards the cap only while they follow each other this closely.
    static let loopWindow: TimeInterval = 5 * 60

    /// Never a session you archived, settled or snoozed, one that waits on you (a question, an approval that the restart
    /// cut off), or one stopped by a usage limit, which has its own resume.
    /// Also a session whose turn had ended while it waited on work in the background that the restart stopped
    /// (`cutBackgroundWork`): it is woken with a note of what will not report back.
    static func shouldContinue(_ run: WorkspaceRun, enabled: Bool, hasPendingQuestion: Bool = false, settled: Bool = false,
                               now: Date = Date()) -> Bool {
        guard enabled, !run.archived, !settled, !hasPendingQuestion else { return false }
        if run.interruptedWhileWaiting == true, !run.provider.capabilities.pendingRequestsSurviveRestart { return false }
        if let until = run.snoozedUntil, until > now { return false }
        // A stop was asked for before the restart: the turn was meant to end, not to go on.
        guard run.stopRequestedAt == nil else { return false }
        let interrupted = run.status == .stopped && run.statusDetail == "interrupted"
        let waiting = run.status == .completed && !(run.cutBackgroundWork?.labels.isEmpty ?? true)
        guard interrupted || waiting else { return false }
        // A turn that ended long ago can still have waited until Nook quit: then the quit is what counts.
        let since = interrupted ? run.updatedAt : (run.cutBackgroundWork?.at ?? run.updatedAt)
        guard run.stoppedByQuit == true || now.timeIntervalSince(since) <= maxAge else { return false }
        guard run.limitedAt == nil else { return false }
        return chainLength(run, now: now) < limit
    }

    /// The subagents still at work when the session's turn ended (any agent that reports them): what it waits on.
    /// Commands and monitors left running are not: most are a dev server or its watcher that nobody waits for.
    static func waitedOn(_ events: [RunEvent]) -> [String] {
        Subagents.list(events.filter { $0.state == .running && Subagents.isLaunch($0) }).map(\.title)
    }

    /// At most this many items in the note, so a long list does not fill the agent's context.
    static let noteLimit = 10

    /// What the agent reads after the restart: the note of the work that stopped (if any), then the usual message.
    static func message(for run: WorkspaceRun) -> String {
        guard let labels = run.cutBackgroundWork?.labels, !labels.isEmpty else { return message }
        return note(labels) + "\n\n" + message
    }

    /// The agent's own language is English: this goes to the agent, not to you.
    static func note(_ labels: [String]) -> String {
        let shown = labels.prefix(noteLimit).map { "- subagent: " + $0 }
        let more = labels.count > noteLimit ? ["- and \(labels.count - noteLimit) more"] : []
        return (["Note: Nook restarted, and this background work was stopped before it finished. It will not report back on "
                 + "its own, so start again what you still need and wait for its result:"] + shown + more).joined(separator: "\n")
    }

    /// Whether the conversation's last turn had ended when Nook stopped: its result (every agent family writes one when
    /// a turn ends, `RunEvent.Kind.result`) comes after your last message. The timeline's events are saved as they
    /// come and the session's status a moment later, so a crash in between leaves a finished turn that reads as cut
    /// off; continuing it would send the agent back to work it already finished.
    static func turnEnded(_ events: [RunEvent]) -> Bool {
        guard let result = events.lastIndex(where: { $0.kind == .result && $0.rolledBack != true }) else { return false }
        guard let message = events.lastIndex(where: { $0.kind == .user && $0.rolledBack != true }) else { return true }
        return result > message
    }

    /// Continuations in a row that still count: none once the last one is older than `loopWindow`.
    static func chainLength(_ run: WorkspaceRun, now: Date = Date()) -> Int {
        let count = run.continuations ?? 0
        guard count > 0, let last = run.lastContinuedAt else { return count }
        return now.timeIntervalSince(last) <= loopWindow ? count : 0
    }
}
