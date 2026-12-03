import Foundation

// What the agent is doing right now, in words rather than a generic "Thinking…": "Running the tests", "Reading
// index.html", "Looking at the results". And which of its commands checked its own work (tests, a build, a linter, a
// type check) and how that went. Both come from the events the agent already sends; nothing here is guessed or made
// up. Everything in this file depends only on Foundation so tests can use it independently.

/// A command the agent ran to check its work, and how it went.
struct VerificationCheck: Equatable, Sendable {
    /// Order is priority: a command that runs the tests also builds, but it is the tests that matter.
    enum Kind: Int, Comparable, Sendable {
        case tests, typecheck, lint, build

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum Outcome: Equatable, Sendable { case running, passed, failed }

    var kind: Kind
    var outcome: Outcome
    var command: String
}

enum Verification {
    /// Commands that only run tests.
    private static let testRunners: Set<String> = ["pytest", "jest", "vitest", "rspec", "phpunit", "ctest", "mocha",
                                                   "karma", "playwright", "cypress", "tox", "nox"]
    private static let linters: Set<String> = ["eslint", "swiftlint", "swiftformat", "ruff", "flake8", "pylint", "rubocop",
                                               "golangci-lint", "shellcheck", "stylelint", "ktlint", "biome", "prettier"]
    private static let typecheckers: Set<String> = ["tsc", "mypy", "pyright", "vue-tsc"]
    /// Build tools and package managers whose sub-command says what they do ("swift test", "npm run build").
    private static let runners: Set<String> = ["npm", "npx", "yarn", "pnpm", "bun", "swift", "go", "cargo", "deno", "mix",
                                               "mvn", "gradle", "gradlew", "make", "dotnet", "xcodebuild", "flutter", "dart",
                                               "rake", "bundle", "poetry", "uv", "python", "python3", "pipenv", "turbo", "nx",
                                               "just", "task", "bazel", "sbt", "composer", "zig"]

    /// What kind of check a shell command is, or nil when it is not one. Looks at every part of a chain
    /// ("cd app && npm test") and keeps the most important.
    static func kind(command: String) -> VerificationCheck.Kind? {
        command.components(separatedBy: separators).compactMap(segmentKind).min()
    }

    private static let separators = CharacterSet(charactersIn: ";|&\n")

    private static func segmentKind(_ segment: String) -> VerificationCheck.Kind? {
        // Its first word alone rules out nearly every segment (a line of a script the agent runs): only then is it
        // split into words, which for a long script was most of the time a long session took to open.
        let firstWord = segment.drop { $0 == " " || $0 == "\t" }.prefix { $0 != " " && $0 != "\t" }
        if !firstWord.contains("="), !wrappers.contains(String(firstWord)), !mayCheck(firstWord) { return nil }
        var words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Leading environment assignments ("CI=1 npm test") and wrappers say nothing about the command.
        while let first = words.first, first.contains("=") && !first.hasPrefix("-") || wrappers.contains(first) {
            words.removeFirst()
        }
        guard let first = words.first else { return nil }
        // Not through URL: this runs for every command of a timeline, on the main thread, each time a turn changes.
        let head = (first.split(separator: "/").last.map(String.init) ?? first).lowercased()
        guard mayCheck(Substring(first)) else { return nil }
        let shell = shells.contains(head)
        let rest = words.dropFirst().map { $0.lowercased() }
        // "bash scripts/core-tests.sh": the script is the command.
        if shell, let script = rest.first, script.hasSuffix(".sh") {
            return segmentKind(rest.joined(separator: " "))
        }
        if let kind = tool(head) { return head == "prettier" && !rest.contains("--check") ? nil : kind }
        if runners.contains(head) {
            // Only the sub-command (and the script or tool it names) counts, not file arguments: "swift test",
            // "npm run test:unit", "python -m pytest", "npx vitest", "xcodebuild … test".
            // Up to the first file it is given ("python script.py test" runs a script, not the tests); xcodebuild names
            // its action last, after the project and scheme.
            let words = rest.filter { !$0.hasPrefix("-") }
            let verbs = head == "xcodebuild" ? words : Array(words.prefix { !$0.contains("/") && !$0.contains(".") }.prefix(2))
            func has(_ word: String) -> Bool {
                verbs.contains { $0 == word || $0.hasPrefix(word + ":") || $0.hasSuffix(":" + word) }
            }
            if let kind = verbs.compactMap(tool).min() { return kind }
            if has("test") || has("tests") || has("unittest") { return .tests }
            if has("typecheck") || has("type-check") || head == "cargo" && has("check") { return .typecheck }
            if has("lint") || has("clippy") || has("vet") { return .lint }
            if has("build") || head == "xcodebuild" { return .build }
            return nil
        }
        // A project's own script: "./scripts/core-tests.sh", "run_tests.sh", "lint.sh".
        guard head.hasSuffix(".sh") || first.hasPrefix("./") else { return nil }
        let name = head.replacingOccurrences(of: ".sh", with: "")
        if name.range(of: #"(^|[-_.])tests?([-_.]|$)"#, options: .regularExpression) != nil { return .tests }
        if name.range(of: #"(^|[-_.])lint([-_.]|$)"#, options: .regularExpression) != nil { return .lint }
        if name.range(of: #"(^|[-_.])build([-_.]|$)"#, options: .regularExpression) != nil { return .build }
        return nil
    }

    private static let wrappers: Set<String> = ["sudo", "env", "time", "exec", "nice"]
    private static let shells: Set<String> = ["bash", "sh", "zsh"]

    /// Whether a command that starts with `word` can be a check at all: a shell running a script, a checking tool, a
    /// build tool, or a script of the project's own.
    private static func mayCheck(_ word: Substring) -> Bool {
        let head = (word.split(separator: "/").last ?? word).lowercased()
        return shells.contains(head) || tool(head) != nil || runners.contains(head) || head.hasSuffix(".sh") || word.hasPrefix("./")
    }

    /// A tool that does one kind of check by its name.
    private static func tool(_ name: String) -> VerificationCheck.Kind? {
        if testRunners.contains(name) { return .tests }
        if typecheckers.contains(name) { return .typecheck }
        if linters.contains(name) { return .lint }
        return nil
    }

    static func outcome(_ state: RunEvent.State?) -> VerificationCheck.Outcome {
        switch state {
        case .failed, .denied: return .failed
        case .done, .allowed: return .passed
        default: return .running
        }
    }

    /// A shell command in the timeline that checks the agent's work, and how it went.
    static func check(_ event: RunEvent) -> VerificationCheck? {
        guard event.kind == .tool, ToolCategory.of(tool: event.tool ?? "") == .command else { return nil }
        // Worked out once per call (its input does not change once sent; its size says when it does): each call is asked
        // again for its group's tally, its turn's fold and its row, and a long session lays out thousands of them as it
        // opens. Keyed by the call, not its command: hashing a long script costs as much as reading it.
        let key = event.id.uuidString + "|" + String(event.detail?.utf8.count ?? -1)
        let found: KnownCheck
        if let known = known.value(key) {
            found = known
        } else {
            let command = AgentActivity.command(event)
            found = KnownCheck(command: command, kind: command.flatMap { kind(command: $0) })
            known.store(key, found)
        }
        guard let command = found.command, let kind = found.kind else { return nil }
        return VerificationCheck(kind: kind, outcome: outcome(event.state), command: command)
    }

    private struct KnownCheck { var command: String?; var kind: VerificationCheck.Kind? }
    private static let known = KindMemo<KnownCheck>(limit: 16_384)

    /// One check per kind, the latest of each (a test run that failed and then passed passed), most important first.
    static func latest(_ checks: [VerificationCheck]) -> [VerificationCheck] {
        var byKind: [VerificationCheck.Kind: VerificationCheck] = [:]
        for check in checks { byKind[check.kind] = check }
        return byKind.values.sorted { $0.kind < $1.kind }
    }

    static func checks(_ events: [RunEvent]) -> [VerificationCheck] {
        latest(events.compactMap(check))
    }
}

/// A small memo from text to what was worked out from it, safe from any thread; it forgets everything once full.
extension RunEvent {
    /// What a tool call's input is worked out by, for the per-event memos: the call and the size of its input. A call's
    /// input does not change once sent (its size says when it does); hashing a long input would cost as much as reading it.
    var inputMemoKey: String {
        id.uuidString + "|" + (tool ?? "") + "|" + String(detail?.utf8.count ?? -1)
    }
}

/// A value kept in a `KindMemo` that may be nil: a miss and a known nil differ.
struct MemoBox<Value> { var value: Value }

final class KindMemo<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Value] = [:]
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func value(_ key: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func store(_ key: String, _ value: Value) {
        lock.lock(); defer { lock.unlock() }
        if values.count >= limit { values.removeAll(keepingCapacity: true) }
        values[key] = value
    }
}

/// What the agent is doing now, as the live line under the timeline says it.
/// What an agent does on your screen through the computer-use tools of the Claude app
/// (`mcp__computer-use__request_full_control`), so a step reads the way the app words it rather than by the tool's name.
enum ScreenAction: String, Equatable, Sendable, CaseIterable {
    case requestAccess, requestFullControl, screenshot, click, type, scroll, openApp

    /// Nil for a tool of another server, or a computer-use tool Nook has no words for (it keeps its MCP label).
    init?(tool: String) {
        guard let mcp = McpToolName(tool) else { return nil }
        let server = mcp.server.lowercased().filter { $0.isLetter }
        guard server.hasSuffix("computeruse") else { return nil }
        switch mcp.tool.lowercased() {
        case "request_access": self = .requestAccess
        case "request_full_control": self = .requestFullControl
        case "screenshot", "zoom": self = .screenshot
        case "left_click", "right_click", "middle_click", "double_click", "triple_click", "left_click_drag", "mouse_move":
            self = .click
        case "type", "key", "hold_key": self = .type
        case "scroll": self = .scroll
        case "open_application": self = .openApp
        default: return nil
        }
    }

    /// The app asks you, in its own prompt, and the agent waits for your answer.
    var asksYou: Bool { self == .requestAccess || self == .requestFullControl }
}

/// What the model writes now that has no row in the timeline yet (`AgentSignal.composing`).
enum AgentComposing: Equatable, Sendable {
    /// A thought it keeps to itself, or one whose words have not come yet.
    case thinking
    /// A tool call, by the tool's name, whose input still streams.
    case call(String)
}

enum AgentActivity: Equatable, Sendable {
    /// Only your message so far.
    case starting
    /// A shell command; its command line or the description the agent gave it.
    case running(String)
    /// A command that checks the work.
    case verifying(VerificationCheck.Kind)
    case reading(String)
    case editing(String)
    case searching(String)
    /// A web search or a page it fetches.
    case browsing(String)
    /// A subagent it started, by what it was asked to do.
    case delegating(String)
    /// It updates its own task list.
    case planning
    /// Something on your screen through Claude's computer-use tools: a click, a screenshot, asking for control.
    case screen(ScreenAction)
    /// Any other tool, by name.
    case using(String)
    /// The headline of what it thinks about.
    case thinking(String)
    /// It writes its answer.
    case writing
    /// A step just finished: it looks at what came back.
    case reviewing
    /// The last step failed: it works out what to do about it.
    case recovering
    /// It summarizes the conversation to free up context (`CompactionProgress`).
    case compacting

    /// A step the agent takes with a tool (a command, a read, an edit…), rather than what it does between its steps.
    var isStep: Bool {
        switch self {
        case .running, .verifying, .reading, .editing, .searching, .browsing, .delegating, .planning, .screen, .using: return true
        case .starting, .thinking, .writing, .reviewing, .recovering, .compacting: return false
        }
    }

    /// How long a step stays on the live line after it ended when nothing else runs yet: the agent usually starts its
    /// next step within this, and the line would otherwise blink "Running …", "Reviewing", "Running …" a few times a
    /// second through quick commands.
    static let stepDwell: TimeInterval = 0.8

    /// A tool call by name and input.
    static func of(tool: String, input: [String: Any], fallback: String = "") -> AgentActivity {
        let name = tool.lowercased()
        if SessionOutputs.taskTools.contains(tool) || SessionOutputs.taskTools.contains(tool.components(separatedBy: "__").last ?? "") {
            return .planning
        }
        if Subagents.isTool(tool) {
            return .delegating((input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
        }
        if ["websearch", "webfetch", "web_search", "web_fetch", "google_web_search"].contains(name) {
            let subject = ["query", "url"].lazy.compactMap { input[$0] as? String }.first ?? fallback
            return .browsing(ToolSummary.oneLine(subject, 80))
        }
        switch ToolCategory.of(tool: tool) {
        case .command:
            let command = ToolSummary.command(input) ?? fallback
            if let kind = Verification.kind(command: command) { return .verifying(kind) }
            // The agent's own description of a command ("Run the tests") reads better than the command.
            let described = (input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return .running(ToolSummary.oneLine(described ?? command, 80))
        case .edit:
            return .editing(ToolSummary.path(input).map { ($0 as NSString).lastPathComponent } ?? fallback)
        case .read:
            return .reading(ToolSummary.path(input).map { ($0 as NSString).lastPathComponent } ?? fallback)
        case .search:
            let subject = ["pattern", "query"].lazy.compactMap { input[$0] as? String }.first ?? fallback
            return .searching(ToolSummary.oneLine(subject, 80))
        case .other:
            if let action = ScreenAction(tool: tool) { return .screen(action) }
            // An MCP tool by its own name, readable: "Search issues" of "mcp__github__search_issues".
            let bare = McpToolName(tool)?.toolLabel ?? tool
            return .using(bare.isEmpty ? fallback : bare)
        }
    }

    /// It waits for you to answer a prompt its own app shows (the Claude app asking to take over your screen).
    var asksYou: Bool {
        if case .screen(let action) = self { return action.asksYou }
        return false
    }

    /// A tool call in a session's timeline: name in `tool`, input as JSON in `detail`, "Bash · npm test" as text.
    static func of(_ event: RunEvent) -> AgentActivity {
        let tool = event.tool ?? ""
        let fallback = subject(event.text) ?? ""
        if tool.hasPrefix(BridgeTool.toolPrefix), BridgeTool.named(tool) == .terminalRun {
            let command = Self.command(event) ?? fallback
            return Verification.kind(command: command).map(AgentActivity.verifying) ?? .running(ToolSummary.oneLine(command, 80))
        }
        return of(tool: tool, input: input(event.detail) ?? [:], fallback: fallback)
    }

    /// The command line of a shell tool call: from its input, else from its summary.
    static func command(_ event: RunEvent) -> String? {
        let input = input(event.detail) ?? [:]
        let tool = event.tool ?? ""
        let command = tool.hasPrefix(BridgeTool.toolPrefix) ? BridgeTool.detail(input) : ToolSummary.command(input)
        return command ?? subject(event.text)
    }

    /// The live line of a session's last turn, also when the model writes something that has no row yet: a thought it
    /// keeps to itself or a tool call whose input still streams. Without that, a long hidden thought or a large file
    /// being written would read "Reviewing the results" for minutes.
    static func current(_ events: [RunEvent], composing: AgentComposing?) -> AgentActivity {
        let shown = current(events)
        guard let composing, !shown.isStep, shown != .compacting else { return shown }
        switch composing {
        case .thinking: return .thinking("")
        case .call(let tool): return of(tool: tool, input: [:])
        }
    }

    /// The live line of a session's last turn: the tool that runs, else what the agent did last.
    static func current(_ events: [RunEvent]) -> AgentActivity {
        let turn = TimelinePresentation.runningTurn(events)
        // While it compacts, the agent does nothing else.
        if CompactionProgress.running(in: turn) != nil { return .compacting }
        if let running = turn.last(where: TimelinePresentation.isLive) { return of(running) }
        // A message you steered in says nothing about what the agent does: it reads it only between steps.
        guard let last = turn.last(where: {
            [.assistant, .thinking, .tool, .fileChange, .error].contains($0.kind) || $0.kind == .user && $0.steer == nil
        }) else {
            return .starting
        }
        switch last.kind {
        case .thinking:
            let headline = TimelinePresentation.headline(last.text)
            return headline.isEmpty ? .reviewing : .thinking(headline)
        case .assistant: return .writing
        case .tool, .fileChange: return last.state == .failed ? .recovering : .reviewing
        case .error: return .recovering
        default: return .starting
        }
    }

    /// The part of a summary after its tool: "npm test" of "Bash · npm test".
    static func subject(_ text: String) -> String? {
        guard let range = text.range(of: " · ") else { return nil }
        let rest = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    static func input(_ json: String?) -> [String: Any]? {
        guard let data = json?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// The task list as the live checklist shows it in the timeline.
enum TaskChecklist {
    /// While the agent works, its list shows in the timeline; a finished list waits above the composer instead.
    static func showsInline(_ steps: [RunTaskStep]?, active: Bool) -> Bool {
        guard active, let steps, !steps.isEmpty else { return false }
        return true
    }

    /// The Tasks strip above the composer: the step (phase) the agent works on now while it works, so it stays in sight
    /// while you scroll or type, and the list it left behind once it stops.
    static func showsAboveComposer(_ steps: [RunTaskStep]?) -> Bool {
        guard let steps, !steps.isEmpty else { return false }
        return true
    }

    /// The strip shows the step as running (with the live light) only while the agent works on it.
    static func isRunning(_ steps: [RunTaskStep], active: Bool) -> Bool {
        active && activeStep(steps) != nil
    }

    /// The text of the step that runs, else nil: a list where nothing runs yet (or any more) has no current step.
    static func activeStep(_ steps: [RunTaskStep]) -> String? {
        steps.first { $0.status == .active }?.text
    }
}

/// The step that just ended, held on the live line for `AgentActivity.stepDwell` while nothing came after it, so quick
/// commands read as one steady line instead of "Running …", "Reviewing", "Running …". The timeline keeps the held step
/// out of its rows for as long, exactly as it does with a step that runs: held by the live line alone, the step showed
/// twice for a moment, as a row and right under it on the shimmering live line, like a shadow.
struct EndedStepHold<ID: Hashable>: Equatable {
    /// The last step whose moment on the live line is over.
    private(set) var released: ID?

    /// The step the live line holds now: `ended` (the step the turn ends with, done and nothing after it), until let go.
    func held(_ ended: ID?) -> ID? { ended == released ? nil : ended }

    mutating func release(_ id: ID) { released = id }
}
