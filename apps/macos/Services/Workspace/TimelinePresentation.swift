import Foundation

// How a session's timeline reads in the narrow notch: a finished turn folds into "Worked for
// 2m 13s" between your message and the agent's answer, consecutive tool calls become one line that says what they did
// ("Ran 3 commands and changed 2 files"), and while the agent works one live line shows what it is doing and thinking.
// Everything in this file depends only on Foundation so tests can use it independently.

/// What a tool call does, for the one-line summary of a group.
enum ToolCategory: Int, Comparable, Sendable {
    // Order is priority in the summary: what changed something comes first.
    case command, edit, read, search, other

    static func < (lhs: ToolCategory, rhs: ToolCategory) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Every agent's tools and Nook's own, by name (`CanonicalTool`).
    static func of(tool: String) -> ToolCategory {
        CanonicalTool.of(tool).category
    }
}

/// How many lines an edit added and removed ("+7 −8"), read from the tool's own input.
struct EditLines: Equatable, Sendable {
    var added = 0
    var removed = 0

    static func + (lhs: EditLines, rhs: EditLines) -> EditLines {
        EditLines(added: lhs.added + rhs.added, removed: lhs.removed + rhs.removed)
    }

    /// Every agent's edit, write and patch (`EditPatch.change`): Claude Code's Edit, MultiEdit and Write, Gemini CLI's
    /// replace and write_file, str_replace and create, an ACP agent's diffs, and a Codex patch.
    /// Nil when the input does not say what changed.
    static func of(tool: String, input: [String: Any]) -> EditLines? {
        var result = EditLines()
        switch EditPatch.change(tool: tool, input: input) {
        case .replace(let replacements):
            for item in replacements { result = result + between(item.old, item.new) }
        case .write(let content):
            result.added = lines(content).count
        case .patch(let patch):
            return of(patch: patch)
        case nil:
            return nil
        }
        return result.added + result.removed > 0 ? result : nil
    }

    /// A tool call in a session's timeline, whose JSON input is in `detail`.
    /// Worked out once per version of the call: the tool tally of a turn, its row and the turn's diff ask for every edit
    /// again on each change of the timeline, and each time parsed the input and diffed its lines.
    static func of(_ event: RunEvent) -> EditLines? {
        guard event.kind == .tool, event.detail != nil else { return nil }
        let key = event.inputMemoKey
        if let known = memo.value(key) { return known.value }
        let found = parsed(event)
        memo.store(key, MemoBox(value: found))
        return found
    }

    private static let memo = KindMemo<MemoBox<EditLines?>>(limit: 8_192)

    private static func parsed(_ event: RunEvent) -> EditLines? {
        guard let json = event.detail, let data = json.data(using: .utf8),
              let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return of(tool: event.tool ?? "", input: input)
    }

    /// A unified diff or a Codex patch ("*** Begin Patch"): its "+" and "-" lines, without the file headers.
    static func of(patch: String) -> EditLines? {
        var result = EditLines()
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+++") || line.hasPrefix("---") { continue }
            if line.hasPrefix("+") { result.added += 1 } else if line.hasPrefix("-") { result.removed += 1 }
        }
        return result.added + result.removed > 0 ? result : nil
    }

    /// The lines that differ between two texts: what is not in their longest common run of lines.
    static func between(_ old: String, _ new: String) -> EditLines {
        var a = lines(old)[...], b = lines(new)[...]
        while let x = a.first, let y = b.first, x == y { a.removeFirst(); b.removeFirst() }
        while let x = a.last, let y = b.last, x == y { a.removeLast(); b.removeLast() }
        // Very large chunks count as replaced whole, as LineDiff shows them.
        guard !a.isEmpty, !b.isEmpty, a.count * b.count <= 250_000 else { return EditLines(added: b.count, removed: a.count) }
        let x = Array(a), y = Array(b)
        var row = Array(repeating: 0, count: y.count + 1)
        for i in x.indices {
            var diagonal = 0
            for j in y.indices {
                let above = row[j + 1]
                row[j + 1] = x[i] == y[j] ? diagonal + 1 : max(row[j + 1], row[j])
                diagonal = above
            }
        }
        let common = row[y.count]
        return EditLines(added: y.count - common, removed: x.count - common)
    }

    private static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var result = text.components(separatedBy: "\n")
        if result.last == "" { result.removeLast() }
        return result
    }
}

/// What a group of tool calls did, counted per category. Edits count files, not calls.
struct ToolTally: Equatable, Sendable {
    var counts: [ToolCategory: Int] = [:]
    var failed = false
    /// The tests, builds and linters among the calls: the latest outcome of each kind.
    var checks: [VerificationCheck] = []
    /// The lines its edits added and removed; nil when none of them says.
    var lines: EditLines?

    init(_ events: [RunEvent]) {
        var editedFiles: Set<String> = []
        var edits = 0
        for event in events {
            if event.state == .failed { failed = true }
            switch event.kind {
            case .fileChange:
                // A file change carries its path in `detail` (or the text).
                editedFiles.insert(event.detail ?? event.text)
            case .tool:
                let category = ToolCategory.of(tool: event.tool ?? "")
                if category == .edit {
                    if let path = Self.path(event) { editedFiles.insert(path) } else { edits += 1 }
                    // A failed edit changed nothing.
                    if event.state != .failed, let changed = EditLines.of(event) { lines = (lines ?? EditLines()) + changed }
                } else {
                    counts[category, default: 0] += 1
                }
            default:
                continue
            }
        }
        let editCount = max(editedFiles.count, edits)
        if editCount > 0 { counts[.edit] = editCount }
        checks = Verification.checks(events)
    }

    /// The categories with a count, in summary order.
    var parts: [(category: ToolCategory, count: Int)] {
        counts.filter { $0.value > 0 }.sorted { $0.key < $1.key }.map { (category: $0.key, count: $0.value) }
    }

    /// The file path in a tool call's JSON input, if it has one; once per version of the call, as the open turn's group
    /// is counted again on every call in it.
    private static func path(_ event: RunEvent) -> String? {
        let key = event.inputMemoKey
        if let known = paths.value(key) { return known.value }
        var found: String?
        if let json = event.detail, let data = json.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            found = ToolSummary.path(object)
        }
        paths.store(key, MemoBox(value: found))
        return found
    }

    private static let paths = KindMemo<MemoBox<String?>>(limit: 8_192)
}

/// One block of the timeline as the notch shows it.
enum TimelineBlock: Identifiable, Equatable {
    case event(RunEvent)
    /// Two or more tool calls (and file changes) in a row.
    case tools(id: UUID, events: [RunEvent], tally: ToolTally)
    /// A finished turn's work between your message and the answer, the `seconds` it took, and the tests and builds it
    /// ran (worked out once here, not on every redraw of the timeline).
    case fold(id: UUID, seconds: Double, blocks: [TimelineBlock], checks: [VerificationCheck])
    /// The work of a turn you steered away from: a message of yours went into it while it ran, so what it did before
    /// folds under "Superseded attempt · Cut off by a steer".
    case superseded(id: UUID, blocks: [TimelineBlock])

    var id: UUID {
        switch self {
        case .event(let event): return event.id
        case .tools(let id, _, _): return id
        case .fold(let id, _, _, _): return id
        case .superseded(let id, _): return id
        }
    }
}

/// The blocks of each turn of the last layout, to make the next one from (`TimelinePresentation.blocks(_:active:cache:)`).
struct TimelineBlockCache {
    struct Turn {
        var events: [RunEvent]
        var open: Bool
        var blocks: [TimelineBlock]
        /// A steer that came after it superseded its work.
        var superseded = false
    }

    fileprivate(set) var turns: [Turn] = []
    /// The tool groups of the last turn, by id, with the calls they were counted from.
    fileprivate var tallies: [UUID: (events: [RunEvent], tally: ToolTally)] = [:]

    init() {}
}

/// What the agent is doing right now: the running (or last) tool and the headline of its latest thinking.
struct LiveActivity: Equatable, Sendable {
    var tool: String?
    var thought: String?
}

enum TimelinePresentation {
    /// Groups the events of a session into blocks. `active`: the last turn is still running. Once it finished, the last
    /// turn folds like the earlier ones.
    static func blocks(_ events: [RunEvent], active: Bool) -> [TimelineBlock] {
        var cache = TimelineBlockCache()
        return blocks(events, active: active, cache: &cache)
    }

    /// The same blocks, made only for the turns that changed since `cache` was filled: while the agent works only its
    /// last turn does, many times a second, and presenting a turn reads every edit's diff and every command's input.
    static func blocks(_ events: [RunEvent], active: Bool, cache: inout TimelineBlockCache) -> [TimelineBlock] {
        // The turns as `visible` splits them: what it hides is never a message of yours nor a wake, so hiding per turn
        // keeps the same turns.
        let turns = split(events)
        var kept: [TimelineBlockCache.Turn] = []
        kept.reserveCapacity(turns.count)
        var blocks: [TimelineBlock] = []
        for (index, turn) in turns.enumerated() {
            let open = index == turns.count - 1 && active
            let superseded = index + 1 < turns.count && turns[index + 1].first?.steer != nil
            if index < cache.turns.count, cache.turns[index].open == open, cache.turns[index].superseded == superseded,
               cache.turns[index].events == turn {
                kept.append(cache.turns[index])
            } else {
                let tallies = cache.tallies
                let shown = visible(turn: turn, hidingRunning: open)
                let made = superseded ? supersede(shown) : present(shown, open: open) { run in
                    if let known = tallies[run[0].id], known.events == run { return known.tally }
                    return ToolTally(run)
                }
                kept.append(TimelineBlockCache.Turn(events: turn, open: open, blocks: made, superseded: superseded))
            }
            blocks += kept[index].blocks
        }
        cache.turns = kept
        // The groups' tallies, for a group that grew by a call in the open turn: the next layout counts it again, and any
        // other group comes back as it was.
        cache.tallies = [:]
        for case .tools(let id, let events, let tally) in kept.last?.blocks ?? [] { cache.tallies[id] = (events, tally) }
        return blocks
    }

    /// Updates `blocks` and `cache` in place when only the last event of `events` changed (streamed answer/thinking text
    /// or running tool output). Re-presents only the trailing turn instead of re-splitting and comparing every earlier
    /// turn on each 50 ms frame. Returns false when a full `blocks(_:active:cache:)` pass is needed instead.
    static func updateLastEvent(_ event: RunEvent, active: Bool, cache: inout TimelineBlockCache,
                                blocks: inout [TimelineBlock], rowsPerTurn: inout [Int]) -> Bool {
        guard !cache.turns.isEmpty else { return false }
        let lastTurnIndex = cache.turns.count - 1
        guard cache.turns[lastTurnIndex].open == active,
              !cache.turns[lastTurnIndex].superseded,
              let lastEventIndex = cache.turns[lastTurnIndex].events.indices.last,
              cache.turns[lastTurnIndex].events[lastEventIndex].id == event.id
        else { return false }
        let previousBlockCount = cache.turns[lastTurnIndex].blocks.count
        guard blocks.count >= previousBlockCount, rowsPerTurn.count == cache.turns.count else { return false }
        cache.turns[lastTurnIndex].events[lastEventIndex] = event
        let tallies = cache.tallies
        let shown = visible(turn: cache.turns[lastTurnIndex].events, hidingRunning: active)
        let made = present(shown, open: active) { run in
            if let known = tallies[run[0].id], known.events == run { return known.tally }
            return ToolTally(run)
        }
        cache.turns[lastTurnIndex].blocks = made
        blocks.removeLast(previousBlockCount)
        blocks.append(contentsOf: made)
        rowsPerTurn[lastTurnIndex] = made.count
        cache.tallies = [:]
        for case .tools(let id, let events, let tally) in made { cache.tallies[id] = (events, tally) }
        return true
    }

    /// `visible` for one turn: the approvals that let a call of the turn through, and the running tool when it is the
    /// last turn and still at work.
    private static func visible(turn: [RunEvent], hidingRunning: Bool) -> [RunEvent] {
        var hidden: Set<UUID> = []
        if turn.contains(where: { $0.kind == .approval && $0.state == .allowed }) {
            let calls = Set(turn.filter { $0.kind == .tool }.map { key($0.tool, $0.text) })
            for approval in turn where approval.kind == .approval && approval.state == .allowed
                && calls.contains(key(approval.tool, approval.text)) {
                hidden.insert(approval.id)
            }
        }
        // A subagent keeps its row (with its time) while it runs: hiding it only while nothing else runs made it come and
        // go with every command the agent ran next to it, and the timeline jumped each time.
        if hidingRunning, let running = turn.last(where: { isLive($0) && !Subagents.isLaunch($0) }) {
            hidden.insert(running.id)
        }
        return hidden.isEmpty ? turn : turn.filter { !hidden.contains($0.id) }
    }

    /// One line per command: an approval you gave says nothing the tool call it let through does not, and the tool that
    /// runs right now is the live line under the timeline (with its time), so neither gets a row of its own.
    static func visible(_ events: [RunEvent], active: Bool) -> [RunEvent] {
        let turns = split(events)
        return turns.enumerated().flatMap { index, turn in
            visible(turn: turn, hidingRunning: active && index == turns.count - 1)
        }
    }

    /// A call the agent waits on right now: what the live line under the timeline shows. A subagent or a command it left
    /// running in the background is not one: the turn goes on without it, and it keeps its own row while it works.
    static func isLive(_ event: RunEvent) -> Bool {
        event.kind == .tool && event.state == .running && !Subagents.isBackground(event) && !BackgroundCommands.isCommand(event)
    }

    /// A tool call and the approval that asked for it share tool and summary; a nested call carries "↳ " in front.
    private static func key(_ tool: String?, _ text: String) -> String {
        (tool ?? "") + "\u{0}" + (text.hasPrefix("↳ ") ? String(text.dropFirst(2)) : text)
    }

    /// The live line for the running turn: the tool that runs (or ran last) and what the agent last thought about.
    static func live(_ events: [RunEvent]) -> LiveActivity {
        let turn = runningTurn(events)
        let tool = turn.last(where: isLive) ?? turn.last { $0.kind == .tool }
        let thought = turn.last { $0.kind == .thinking }.map { headline($0.text) }
        return LiveActivity(tool: tool?.text, thought: thought.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Every event inside blocks, in order: what a fold or a group holds.
    static func events(_ blocks: [TimelineBlock]) -> [RunEvent] {
        blocks.flatMap { block -> [RunEvent] in
            switch block {
            case .event(let event): return [event]
            case .tools(_, let events, _): return events
            case .fold(_, _, let inner, _): return events(inner)
            case .superseded(_, let inner): return events(inner)
            }
        }
    }

    /// The first bold heading of a thought ("**Checking the tests**"), or its first sentence.
    static func headline(_ text: String, limit: Int = 110) -> String {
        if let start = text.range(of: "**"), let end = text.range(of: "**", range: start.upperBound..<text.endIndex) {
            let bold = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !bold.isEmpty { return ToolSummary.oneLine(bold, limit) }
        }
        let flat = ToolSummary.oneLine(text, 400)
        if let stop = flat.firstIndex(where: { ".!?".contains($0) }) {
            let sentence = String(flat[...stop])
            if sentence.count >= 12 { return ToolSummary.oneLine(sentence, limit) }
        }
        return ToolSummary.oneLine(flat, limit)
    }

    // MARK: Turns

    /// The last of `split`'s turns, found from the end: what the live line, the running command and the subagents read,
    /// without splitting the whole session for it.
    static func lastTurn(_ events: [RunEvent]) -> [RunEvent] {
        guard let start = events.lastIndex(where: { $0.kind == .user || $0.kind == .system && $0.tool == "wake" }) else {
            return split(events).last ?? events
        }
        // News about a pull request can start a turn inside the tail (see `split`): the tail is one turn or a few.
        return split(Array(events[start...])).last ?? []
    }

    /// The step a working session's events end with, once it ended and nothing came after it: what the live line holds a
    /// moment (`EndedStepHold`). Not a command or subagent left running in the background: the live line never shows those.
    static func endedStep(_ events: [RunEvent]) -> RunEvent? {
        guard let last = events.last, last.kind == .tool, last.state != .running,
              !Subagents.isBackground(last), !BackgroundCommands.isCommand(last) else { return nil }
        return last
    }

    /// The turn the agent runs, for its live line: from the last message that started a turn (or wake), across every
    /// message you steered into it since. A steer starts a turn of its own in the timeline, but the agent goes on with
    /// what it did and reads the steer only after the tool that runs returns: the live line keeps showing that tool
    /// instead of "Starting…" until then. News about a pull request after a finished turn starts one too (see `split`).
    static func runningTurn(_ events: [RunEvent]) -> [RunEvent] {
        guard let start = events.lastIndex(where: { $0.kind == .user && $0.steer == nil || $0.kind == .system && $0.tool == "wake" })
        else { return events }
        var from = start
        var ended = false
        for index in start..<events.count {
            if ended && isNews(events[index]) { from = index; ended = false }
            if events[index].kind == .result { ended = true }
        }
        return Array(events[from...])
    }

    /// A turn starts at each message of yours, where the agent woke up by itself after background work, and at news about
    /// a watched pull request or a change to the session itself that came after the turn before it had ended (`isNews`,
    /// `isSessionChange`); anything before the first one is a turn of its own.
    static func split(_ events: [RunEvent]) -> [[RunEvent]] {
        var turns: [[RunEvent]] = []
        var ended = false
        for event in events {
            if event.kind == .user || event.kind == .system && event.tool == "wake" || turns.isEmpty
                || ended && (isNews(event) || isSessionChange(event)) {
                turns.append([event])
                ended = false
            } else {
                turns[turns.count - 1].append(event)
            }
            if event.kind == .result { ended = true }
        }
        return turns
    }

    /// Where the agent woke up by itself after background work it left running (a build, a monitor) ended.
    static func isWake(_ event: RunEvent) -> Bool {
        event.kind == .system && event.tool == "wake"
    }

    /// News about a pull request the session watches ("ws.prwatch.news"): Nook hands it to the agent without a message of
    /// yours, so once the turn before it ended it starts a turn of its own. Folded into the earlier turn, that turn's answer
    /// went under "Worked for…" and only the reply to the news stayed in sight.
    static func isNews(_ event: RunEvent) -> Bool {
        event.kind == .system && event.tool == "prwatch"
    }

    /// A change Nook made to the session between turns: another agent, account or model (`switch`), the summary handed to
    /// it (`handoff`), going on by itself after a switch or a limit (`resume`), a new conversation (`clear`). It starts a
    /// turn of its own after a finished turn, so it stays in sight between the turns instead of folding into "Worked
    /// for…" of the turn before (above that turn's answer, as if it had happened during it).
    static func isSessionChange(_ event: RunEvent) -> Bool {
        guard event.kind == .system, let tool = event.tool else { return false }
        return ["switch", "handoff", "resume", "clear"].contains(tool)
    }

    private static func present(_ turn: [RunEvent], open: Bool,
                                tally: ([RunEvent]) -> ToolTally = { ToolTally($0) }) -> [TimelineBlock] {
        guard let first = turn.first else { return [] }
        let finished = turn.last { $0.kind == .result }
        let troubled = turn.contains { $0.kind == .error || $0.kind == .approval && $0.state == .pending }
            || finished?.state == .failed
        // Fold only a turn that ended well: its answer stays, the work in between folds away.
        guard !open, first.kind == .user || isNews(first), let finished, !troubled,
              let answer = turn.lastIndex(where: { $0.kind == .assistant && !BackgroundWork.isNotice($0) }) else {
            return group(turn, tally: tally)
        }
        let between = turn.enumerated().filter { $0.offset != 0 && $0.offset != answer && $0.element.kind != .result }.map(\.element)
        // Files it handed you and pages it showed you stay in view next to its answer: they are what the work made, not
        // part of it.
        // So does the line that this turn was stopped to switch to another agent or account.
        func isShown(_ event: RunEvent) -> Bool {
            SharedFiles.isShare(event) || event.kind == .page || event.kind == .system && event.tool == "switch-stop"
        }
        let shared = between.filter(isShown)
        let work = between.filter { !isShown($0) }
        guard work.contains(where: { $0.kind != .assistant || BackgroundWork.isNotice($0) }) else { return group(turn, tally: tally) }
        let seconds = max(0, finished.date.timeIntervalSince(first.date))
        // The fold takes the id of the first work it hides: never the same as a block shown next to it.
        return [.event(first), .fold(id: work[0].id, seconds: seconds, blocks: group(work), checks: Verification.checks(work))]
            + shared.map { .event($0) } + [.event(turn[answer]), .event(finished)]
    }

    /// A turn a steer cut off: the message that started it stays, its work folds into one "Superseded attempt" block.
    /// Errors and approvals still waiting on you stay in sight next to it.
    static func supersede(_ turn: [RunEvent]) -> [TimelineBlock] {
        guard let first = turn.first else { return [] }
        let starts = first.kind == .user
        let rest = starts ? Array(turn.dropFirst()) : turn
        let pinned: (RunEvent) -> Bool = { $0.kind == .error || $0.kind == .approval && $0.state == .pending }
        let work = rest.filter { !pinned($0) && $0.kind != .result }
        guard let anchor = work.first else { return group(turn) }
        return (starts ? [.event(first)] : []) + [.superseded(id: anchor.id, blocks: group(work))]
            + rest.filter(pinned).map { .event($0) }
    }

    /// Two or more tool calls in a row become one block, also across the agent's thinking between them and its notes
    /// that it started work in the background (see BackgroundWork.notice): those open with the block. Thinking before the first call or after the last stays on its own, and errors and
    /// approvals are never hidden inside a group.
    static func group(_ events: [RunEvent], tally: ([RunEvent]) -> ToolTally = { ToolTally($0) }) -> [TimelineBlock] {
        var blocks: [TimelineBlock] = []
        var run: [RunEvent] = []
        // A subagent it started is a row of its own, never counted away in a group.
        // So are the files it handed you (SharedFiles).
        func isWork(_ event: RunEvent) -> Bool {
            (event.kind == .tool && !Subagents.isLaunch(event) && !SharedFiles.isShare(event)) || event.kind == .fileChange
        }
        func flush() {
            // Thinking before the first tool and after the last belongs to what comes around the group.
            var leading: [RunEvent] = []
            while let first = run.first, !isWork(first) { leading.append(run.removeFirst()) }
            var trailing: [RunEvent] = []
            while let last = run.last, !isWork(last) { trailing.insert(run.removeLast(), at: 0) }
            blocks += leading.map { TimelineBlock.event($0) }
            if run.filter(isWork).count >= 2 {
                blocks.append(.tools(id: run[0].id, events: run, tally: tally(run)))
            } else {
                blocks += run.map { TimelineBlock.event($0) }
            }
            blocks += trailing.map { TimelineBlock.event($0) }
            run = []
        }
        for event in events {
            if isWork(event) || event.kind == .thinking || BackgroundWork.isNotice(event) {
                run.append(event)
            } else {
                flush()
                blocks.append(.event(event))
            }
        }
        flush()
        return blocks
    }
}

/// A subagent the agent started (Claude Code's Task or Agent tool, Codex's spawned agents): the subagent bar, its row in
/// the timeline and the Subagents side panel show it.
struct SubagentInfo: Identifiable, Equatable, Sendable {
    var id: UUID
    /// "Explore", "general-purpose"…
    var kind: String
    var title: String
    var prompt: String
    var state: RunEvent.State?
    var output: String?
    /// Started to run in the background: the turn goes on (or ends) while it works.
    var background = false
    var started: Date = .distantPast
    /// What it thought, wrote and did while it worked, when its agent passes that on (`SubagentStep`).
    var steps: [SubagentStep] = []
    /// The id its agent knows it by while it runs in the background (Claude Code's `agentId`): what Stop names.
    var taskID: String? = nil
    /// How far it is while it runs, when earlier subagents of its kind say (`WorkProgress`).
    var progress: WorkProgress? = nil

    var isRunning: Bool { state == nil || state == .running || state == .pending }
    var failed: Bool { state == .failed || state == .denied || state == .expired }

    /// What it answered: nothing while it runs, and not the note that it was started in the background.
    var answer: String? {
        guard !isRunning, let output, !output.isEmpty, !Subagents.isLaunchNote(output) else { return nil }
        return output
    }
}

enum Subagents {
    /// Whether a tool starts a subagent, for every agent (`CanonicalTool`).
    static func isTool(_ name: String) -> Bool { CanonicalTool.isSubagent(name) }

    /// The subagents of the latest turn, in the order they started.
    static func latest(_ events: [RunEvent]) -> [SubagentInfo] {
        list(TimelinePresentation.split(events).last ?? [])
    }

    /// The subagents the bar above the composer shows: those started since your last message (a wake after background
    /// work is the same piece of work), and any still running from before it.
    static func current(_ events: [RunEvent]) -> [SubagentInfo] {
        current(events, listed: list(events))
    }

    /// The same from `listed`, the session's whole `list` (in its order): only the events since your last message are
    /// read, not the whole session again.
    static func current(_ events: [RunEvent], listed: [SubagentInfo]) -> [SubagentInfo] {
        let start = events.lastIndex { $0.kind == .user } ?? events.startIndex
        let recent = Set(events[start...].lazy.filter(isLaunch).map(\.id))
        return listed.filter { !recent.contains($0.id) && $0.isRunning } + listed.filter { recent.contains($0.id) }
    }

    /// The event is a subagent the agent started (not a call of a subagent's own).
    static func isLaunch(_ event: RunEvent) -> Bool {
        event.kind == .tool && event.tool.map(isTool) == true && !event.text.hasPrefix("↳")
    }

    /// The subagent was started with `run_in_background`: its call returns at once, and it ends later.
    static func isBackground(_ event: RunEvent) -> Bool {
        guard isLaunch(event), let detail = event.detail, detail.contains("run_in_background") else { return false }
        return (input(event)["run_in_background"] as? Bool) == true
    }

    /// A subagent started in the background still runs, from any turn.
    static func backgroundRunning(_ events: [RunEvent]) -> Bool {
        events.contains { $0.state == .running && isBackground($0) }
    }

    /// The output of a call that only started a subagent in the background ("Async agent launched successfully…").
    static func isLaunchNote(_ output: String) -> Bool {
        output.hasPrefix("Async agent launched")
    }

    /// The agent id a background launch note names ("Async agent launched successfully.\nagentId: a1b2 …").
    static func taskID(launchNote output: String?) -> String? {
        guard let output, isLaunchNote(output), let range = output.range(of: "agentId: ") else { return nil }
        let id = output[range.upperBound...].prefix { !$0.isWhitespace && $0 != "," && $0 != ")" }
        return id.isEmpty ? nil : String(id)
    }

    /// The subagent a background task stands for: by the call that started it, else by the agent id its launch named.
    static func event(for update: BackgroundTaskUpdate, in events: [RunEvent]) -> RunEvent? {
        if let call = update.toolUseID, let event = events.last(where: { $0.callID == call && isLaunch($0) }) { return event }
        guard let task = update.taskID, !task.isEmpty else { return nil }
        return events.last { isLaunch($0) && ($0.output?.contains("agentId: " + task) == true || $0.callID == task) }
    }

    /// Changes when the subagents do: one starts, ends, or takes another step. For the dot on the Subagents tab.
    static func signature(_ agents: [SubagentInfo]) -> String {
        agents.map { $0.id.uuidString + ($0.isRunning ? "+" : "-") + String($0.steps.count) }.joined(separator: ",")
    }

    static func list(_ events: [RunEvent]) -> [SubagentInfo] {
        events.compactMap { event in
            guard isLaunch(event) else { return nil }
            let input = input(event)
            let kind = (input["subagent_type"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "agent"
            let title = (input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? event.text
            return SubagentInfo(id: event.id, kind: kind, title: title, prompt: (input["prompt"] as? String) ?? "",
                                state: event.state, output: event.output,
                                background: (input["run_in_background"] as? Bool) == true, started: event.date,
                                steps: event.subagentSteps ?? [], taskID: taskID(launchNote: event.output))
        }
    }

    private static func input(_ event: RunEvent) -> [String: Any] {
        event.detail.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}

/// A command the agent left running in the background (a dev server, a watcher, a long build): the bar above the
/// composer and the Subagents side panel show it while it runs, as they show a subagent.
struct BackgroundCommandInfo: Identifiable, Equatable, Sendable {
    var id: UUID
    /// What the agent said it is for ("Start the dev server"), else the command itself.
    var title: String
    var command: String
    var state: RunEvent.State?
    var output: String?
    var started: Date
    /// How far it is while it runs: what it printed, or how long it took before (`WorkProgress`).
    var progress: WorkProgress? = nil

    var isRunning: Bool { state == nil || state == .running || state == .pending }
    var failed: Bool { state == .failed || state == .denied || state == .expired }

    /// The command with what its latest reading found: the share done its output file reports (Claude Code writes what
    /// a background command prints there, not into its call).
    func reading(_ activity: BackgroundCommandActivity?) -> BackgroundCommandInfo {
        guard isRunning, let reported = activity?.reported else { return self }
        var command = self
        command.progress = WorkProgress(reported: reported, started: started, expected: progress?.expected)
        return command
    }

    /// What the command printed, without the note an agent gets when it starts one in the background ("Command running
    /// in background with ID: b3k9. Output is being written to: … Read on that file path"), or when its call ran past
    /// its time limit and moved there ("Command did not complete within its 600s timeout and was moved to the
    /// background …"): that note says nothing about how the command is doing. Nil when nothing else is left.
    var printed: String? {
        guard var text = output?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.hasPrefix("Command running in background with ID:")
            || (text.hasPrefix("Command did not complete within") && text.contains("moved to the background")) {
            guard let end = text.range(of: "Read on that file path") else { return nil }
            text = String(text[end.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        }
        return text.isEmpty ? nil : text
    }
}

/// Commands an agent leaves running after their call returned: Claude Code's Bash (or PowerShell) started with
/// `run_in_background`, or any call its `task_started` names (a command it moved to the background, a monitor), and a
/// command Codex (app-server) still ran when its turn ended. Each stays running, also after its turn, until its own end
/// arrives (Claude Code's `task_notification`, Codex's `commandFinished`), so the session does not look done while it is
/// not. Marked on the event (`RunEvent.background`) once Nook knows.
enum BackgroundCommands {
    /// The call asks to run in the background (`run_in_background`); a subagent launch is a subagent (`Subagents`).
    static func asksBackground(_ event: RunEvent) -> Bool {
        guard event.kind == .tool, !Subagents.isLaunch(event), !event.text.hasPrefix("↳"),
              let detail = event.detail, detail.contains("run_in_background") else { return false }
        return (input(event)["run_in_background"] as? Bool) == true
    }

    /// The event is a command left running in the background, or one that was.
    static func isCommand(_ event: RunEvent) -> Bool {
        // The cheap test first: almost no call is one, and a session has thousands of them.
        guard event.kind == .tool,
              event.background == true || event.detail.map({ SearchText.contains($0, "run_in_background") }) == true else { return false }
        return !Subagents.isLaunch(event) && (event.background == true || asksBackground(event))
    }

    /// A background command still runs, from any turn.
    static func running(_ events: [RunEvent]) -> Bool {
        events.contains { $0.state == .running && isCommand($0) }
    }

    /// A monitor: a command that watches something and wakes the agent for every line it prints (Claude Code's
    /// `Monitor`, Grok's monitor tool), by the name of its tool, whatever agent runs it.
    static func isMonitor(_ event: RunEvent) -> Bool {
        guard isCommand(event) else { return false }
        let name = (event.tool ?? "").lowercased()
        return name == "monitor" || name.hasPrefix("monitor ") || name.hasSuffix("__monitor")
    }

    /// A monitor still runs, from any turn.
    static func monitorRunning(_ events: [RunEvent]) -> Bool {
        events.contains { $0.state == .running && isMonitor($0) }
    }

    /// The commands the bar above the composer shows: those started since your last message, and any still running
    /// from before it (as `Subagents.current`).
    static func current(_ events: [RunEvent]) -> [BackgroundCommandInfo] {
        current(events, listed: list(events))
    }

    /// The same from `listed`, the session's whole `list` (in its order): only the events since your last message are
    /// read, not the whole session again.
    static func current(_ events: [RunEvent], listed: [BackgroundCommandInfo]) -> [BackgroundCommandInfo] {
        let start = events.lastIndex { $0.kind == .user } ?? events.startIndex
        let recent = Set(events[start...].lazy.filter(isCommand).map(\.id))
        return listed.filter { !recent.contains($0.id) && $0.isRunning } + listed.filter { recent.contains($0.id) }
    }

    /// The command a background task stands for: by the call that started it, else by the task id its output names
    /// ("Command running in background with ID: b3k9").
    static func event(for update: BackgroundTaskUpdate, in events: [RunEvent]) -> RunEvent? {
        if let call = update.toolUseID,
           let event = events.last(where: { $0.kind == .tool && $0.callID == call && !Subagents.isLaunch($0) && !$0.text.hasPrefix("↳") }) {
            return event
        }
        guard let task = update.taskID, !task.isEmpty else { return nil }
        return events.last { isCommand($0) && $0.output?.contains("ID: " + task) == true }
    }

    /// How a command's end counts: a failure, or one Claude Code killed that the agent did not ask to stop (it hung
    /// past its time limit, say). One the agent stopped itself (TaskStop) ended as it wanted.
    static func failed(_ status: BackgroundTaskUpdate.Status, update: BackgroundTaskUpdate, in events: [RunEvent]) -> Bool {
        switch status {
        case .completed, .stopped: return false
        case .failed: return true
        case .killed: return !stoppedByAgent(update, in: events)
        }
    }

    /// The agent asked to stop this task itself (Claude Code's TaskStop, or the older KillShell/KillBash).
    static func stoppedByAgent(_ update: BackgroundTaskUpdate, in events: [RunEvent]) -> Bool {
        guard let task = update.taskID, !task.isEmpty else { return false }
        let stops: Set<String> = ["TaskStop", "KillShell", "KillBash"]
        return events.contains { event in
            event.kind == .tool && stops.contains(event.tool ?? "") && (event.detail?.contains(task) == true || event.text.contains(task))
        }
    }

    /// The order to list them in: those still at work first, then the failed ones, then the rest; newest first within each.
    static func ordered(_ commands: [BackgroundCommandInfo]) -> [BackgroundCommandInfo] {
        let rank: (BackgroundCommandInfo) -> Int = { $0.isRunning ? 0 : ($0.failed ? 1 : 2) }
        return commands.enumerated()
            .sorted { rank($0.element) != rank($1.element) ? rank($0.element) < rank($1.element) : $0.offset > $1.offset }
            .map(\.element)
    }

    /// Changes when the commands do: one starts or ends. For the dot on the Subagents tab.
    static func signature(_ commands: [BackgroundCommandInfo]) -> String {
        commands.map { $0.id.uuidString + ($0.isRunning ? "+" : "-") }.joined(separator: ",")
    }

    static func list(_ events: [RunEvent]) -> [BackgroundCommandInfo] {
        events.compactMap { event in
            guard isCommand(event) else { return nil }
            let command = AgentActivity.command(event) ?? event.detail ?? event.text
            let description = (input(event)["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return BackgroundCommandInfo(id: event.id, title: description ?? ToolSummary.oneLine(command, 120), command: command,
                                         state: event.state, output: event.output, started: event.date)
        }
    }

    private static func input(_ event: RunEvent) -> [String: Any] {
        event.detail.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}

/// What one turn changed: the files, from the turn's own edits and file changes, and
/// the snapshots around it when the session has them.
enum TurnChanges {
    struct Turn: Equatable, Sendable {
        var start: Date
        var end: Date
        var files: [String]
    }

    /// Per finished turn, keyed by the id of the event that ends it (its result): when it ran and the files it touched,
    /// in order.
    static func byTurnEnd(_ events: [RunEvent]) -> [UUID: Turn] {
        var result: [UUID: Turn] = [:]
        for turn in TimelinePresentation.split(events) {
            guard let first = turn.first, let end = turn.last(where: { $0.kind == .result }) else { continue }
            let files = self.files(turn)
            if !files.isEmpty { result[end.id] = Turn(start: first.date, end: end.date, files: files) }
        }
        return result
    }

    /// The files of a turn: file changes by path, edit tools by the path in their input.
    static func files(_ turn: [RunEvent]) -> [String] {
        var seen: [String] = []
        for event in turn {
            var path: String?
            switch event.kind {
            case .fileChange:
                path = event.detail ?? event.text
            case .tool where ToolCategory.of(tool: event.tool ?? "") == .edit:
                path = event.detail.flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    .flatMap(ToolSummary.path)
            default:
                continue
            }
            if let path, !path.isEmpty, !seen.contains(path) { seen.append(path) }
        }
        return seen
    }

    /// The snapshots around a turn that started at `start` and ended at `end`: the last one made before it, and the first
    /// one made after it (nil: compare with the files as they are now). The session's first snapshot is made in the
    /// background while the first turn already runs, so it is dated just after that turn started: it still counts as
    /// the turn's "before". Without it the first turn compared against HEAD, and once the agent committed its work
    /// the card said "+0 −0".
    static func checkpoints(_ checkpoints: [RunCheckpoint], start: Date, end: Date) -> (before: RunCheckpoint, after: RunCheckpoint?)? {
        let initial = checkpoints.first.flatMap { $0.date < end ? $0 : nil }
        guard let before = checkpoints.last(where: { $0.date <= start }) ?? initial else { return nil }
        return (before, checkpoints.first { $0.date >= end && $0.date > before.date })
    }
}

/// One alert per piece of background work: a monitor wakes the agent for every line it prints, so the turn of such a
/// wake ends many times while the monitor still runs. That turn's completion is held (no notification, no result for a
/// delegating session) until a wake turn ends with no monitor left running, or the monitor ends with its process.
/// For every agent whose timeline reports monitors.
enum WakeCompletion {
    /// The latest turn is a wake the agent took by itself, and a monitor still runs.
    static func holds(_ events: [RunEvent]) -> Bool {
        guard let turn = TimelinePresentation.split(events).last, let first = turn.first,
              first.kind == .system, first.tool == "wake" else { return false }
        return BackgroundCommands.monitorRunning(events)
    }
}

/// Work an agent left running in the background, finished after its turn.
enum BackgroundWork {
    /// The session still has work running in the background after its turn, so it should stay open (up to four hours
    /// instead of thirty minutes): from the latest turn, a tool still running when it ended, or one started
    /// to run in the background. It ends with a turn the agent woke up for by itself. `before` is what was known.
    static func pending(after events: [RunEvent], before: Bool) -> Bool {
        // A subagent or command still working in the background, from this turn or an earlier one.
        if Subagents.backgroundRunning(events) || BackgroundCommands.running(events) { return true }
        guard let turn = TimelinePresentation.split(events).last else { return before }
        let started = turn.contains { event in
            guard event.kind == .tool else { return false }
            if event.state == .running { return true }
            guard let detail = event.detail, detail.contains("run_in_background") else { return false }
            let input = detail.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return (input?["run_in_background"] as? Bool) == true
        }
        if started { return true }
        if turn.first?.kind == .system, turn.first?.tool == "wake" { return false }
        return before
    }

    /// The tasks of a message that only says it started work in the background and waits for it, as Antigravity writes
    /// after each command it leaves running ("task-148 has been launched in the background. I will wait for it to
    /// complete before proceeding."): a quiet line among the commands, not an answer. Empty for any other text.
    static func notice(_ text: String) -> [String] {
        // Most answers are longer than a notice: their size alone rules them out, before counting characters.
        guard !text.isEmpty, text.utf8.count <= 8_000, mayBeNotice(text), text.count <= 2_000, let regex = noticePattern else { return [] }
        var tasks: [String] = []
        var end = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), whole.lowerBound == end, let task = Range(match.range(at: 1), in: text) else { return [] }
            tasks.append(String(text[task]))
            end = whole.upperBound
        }
        return end == text.endIndex ? tasks : []
    }

    /// Whether `text` ends as a notice does ("… in the background." or "… before proceeding."), from its last few
    /// characters only. Every assistant message of the turn is checked on each streamed update, and the pattern ran over
    /// every one of them in full (an ICU regex, case-insensitive) for each few words the agent typed.
    private static func mayBeNotice(_ text: String) -> Bool {
        let tail = text.utf8.suffix(48)
        guard let end = String(tail)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return true }
        let words = end.hasSuffix(".") ? String(end.dropLast()) : end
        return words.hasSuffix("background") || words.hasSuffix("proceeding")
    }

    /// Compiled once: every assistant message of a session is checked against it each time its timeline is laid out.
    private static let noticePattern = try? NSRegularExpression(
        pattern: #"\s*([\w.-]+) has been (?:launched|started) in the background\.?(?:\s*I will wait for it to (?:complete|finish) before proceeding\.?)?\s*"#,
        options: [.caseInsensitive])

    static func isNotice(_ event: RunEvent) -> Bool {
        event.kind == .assistant && !notice(event.text).isEmpty
    }

    /// What Codex gets when a background command finished: the command, its exit code and the end of its output.
    static func codexMessage(command: String, exitCode: Int?, output: String) -> String {
        let exit = exitCode.map(String.init) ?? "unknown"
        var message = "Background command completed (exit \(exit)): \(command)"
        let lines = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        var tail = lines.suffix(40).joined(separator: "\n")
        if tail.count > 4000 { tail = String(tail.suffix(4000)) }
        if !tail.isEmpty { message += "\n\nOutput tail:\n" + tail }
        return message
    }
}

extension AgentToolStep {
    /// `init(event:)`, worked out once per version of the call. A tool row draws its step on every redraw, and the
    /// timeline redraws every drawn row on each structural change while an agent works: making the step parses the
    /// input's JSON and diffs an edit's lines. A call changes by its state, title, input or output (they grow; their size
    /// says when), so those are the key; hashing a long output would cost as much as reading it.
    static func memoized(_ event: RunEvent) -> AgentToolStep {
        let key = event.id.uuidString + "|" + (event.state?.rawValue ?? "") + "|" + (event.tool ?? "") + "|"
            + String(event.detail?.utf8.count ?? -1) + "|" + String(event.output?.utf8.count ?? -1) + "|" + event.text
        if let known = memo.value(key) { return known }
        let step = AgentToolStep(event: event)
        memo.store(key, step)
        return step
    }

    private static let memo = KindMemo<AgentToolStep>(limit: 4_096)

    /// A tool call of a session Nook runs as a step of an agent's own transcript, so both read alike ("Ran npm test",
    /// "Edited Login.swift") in the shared work lines (`TranscriptWorkLine`). The event's title is "Tool · what it was
    /// about"; the input gives the command, the file and a task list.
    init(event: RunEvent) {
        let tool = event.tool ?? ""
        var title = event.text
        if title.hasPrefix("↳ ") { title.removeFirst(2) }
        let summary: String
        if let range = title.range(of: " · ") {
            summary = String(title[range.upperBound...])
        } else {
            summary = title == tool ? "" : title
        }
        self.init(id: event.id.uuidString, name: tool, summary: summary)
        switch event.state ?? .done {
        case .failed, .denied: state = .failed
        case .running, .pending: state = .running
        default: state = .done
        }
        let input = AgentActivity.input(event.detail) ?? [:]
        command = ToolSummary.command(input)
        path = ToolSummary.path(input)
        file = path
        lines = state == .failed ? nil : EditLines.of(event)
        tasks = SessionOutputs.taskList(tool: tool, input: input)
        output = event.output.map(McpUI.stripped).flatMap { $0.isEmpty ? nil : $0 }
        if state == .failed {
            error = output?.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
        }
    }
}

// MARK: - How much of the work a timeline shows

/// How much of the agent's work a session's timeline shows. Everything: every step. Without finished steps: a command,
/// edit, read or search that went fine is left out; one that runs, waits or failed stays. Without steps: every command,
/// edit, read and search is left out, its thinking stays. Zen: only the conversation, your messages and the agent's
/// final answer of each turn. What waits on you or went wrong (approvals, errors) and Nook's own lines (a switch,
/// `/clear`) always stay; the find bar always searches everything.
enum TimelineDetail: String, Codable, CaseIterable, Identifiable, Sendable {
    case everything, hideSucceeded, noTools, zen

    var id: String { rawValue }

    var titleKey: String { "ws.detail." + rawValue }

    var symbol: String {
        switch self {
        case .everything: return "list.bullet"
        case .hideSucceeded: return "checkmark.circle"
        case .noTools: return "wrench.and.screwdriver"
        case .zen: return "leaf"
        }
    }

    /// Whether the event stays, on its own (Zen's "final answer of a turn" is decided in `filter`, which sees the turn).
    func keeps(_ event: RunEvent) -> Bool {
        switch event.kind {
        case .user, .assistant, .approval, .error, .system, .result, .page:
            return true
        case .tool, .fileChange:
            switch self {
            case .everything: return true
            case .hideSucceeded: return !Self.succeeded(event)
            case .noTools, .zen: return false
            }
        case .thinking:
            return self != .zen
        }
    }

    /// A step that is over and went fine; a running background command, a pending step or a failure is not.
    private static func succeeded(_ event: RunEvent) -> Bool {
        switch event.state {
        case .running, .pending, .failed, .denied, .expired: return false
        case .done, .allowed, nil: return true
        }
    }

    func filter(_ events: [RunEvent]) -> [RunEvent] {
        guard self != .everything else { return events }
        guard self == .zen else { return events.filter(keeps) }
        // Zen: of the agent's messages in a turn (everything between two of yours) only the last one stays.
        var finalAnswers = Set<UUID>()
        var lastAnswer: UUID?
        for event in events {
            switch event.kind {
            case .user:
                if let lastAnswer { finalAnswers.insert(lastAnswer) }
                lastAnswer = nil
            case .assistant:
                lastAnswer = event.id
            default:
                break
            }
        }
        if let lastAnswer { finalAnswers.insert(lastAnswer) }
        return events.filter { event in
            event.kind == .assistant ? finalAnswers.contains(event.id) : keeps(event)
        }
    }

    /// What a session shows: its own choice, otherwise the one in Settings.
    static func resolve(session: TimelineDetail?, global: TimelineDetail) -> TimelineDetail {
        session ?? global
    }
}
