import Foundation

// Workflows: a saved list of steps Nook carries out by itself, one after the other, and keeps on disk after every step,
// so a workflow survives a restart of Nook and goes on where it was. A step is an agent prompt (in a new session, a new
// worktree, or the session of an earlier step), a wait for steps that went on without waiting, a question to you with
// options, a shell command (behind the nook.json trust gate), a fan-out of prompts over a pool of parallel sessions with
// a concurrency limit, or a join that collects the fan-out's results (and lets an agent combine them).
// Foundation only, so tests can use it independently; `AgentWorkflowRunner` drives it in the app.

/// A workflow as you (or a project's nook.json, or an agent) wrote it.
struct AgentWorkflow: Codable, Equatable, Identifiable, Sendable {
    /// Where it comes from. Only your own workflows run their shell commands without asking; a project's nook.json and
    /// an agent's workflow go through the trust gate (`ProjectScriptApprovals`), command by command.
    enum Origin: String, Codable, Sendable {
        case user, project, agent
    }

    var id: UUID
    var name: String
    var steps: [AgentWorkflowStep]
    var origin: Origin = .user
    var updatedAt: Date? = nil

    init(id: UUID = UUID(), name: String, steps: [AgentWorkflowStep], origin: Origin = .user) {
        self.id = id
        self.name = name
        self.steps = steps
        self.origin = origin
    }
}

/// One step. A flat shape: the fields that do not belong to its kind stay at their defaults.
struct AgentWorkflowStep: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        /// A prompt for an agent, in a new session (or `session`'s).
        case agent
        /// Waits until the agent steps that went on without waiting (`noWait`) are done.
        case wait
        /// Asks you, with `options`; the answer is the step's result.
        case question
        /// A shell command in the workflow's folder; its output is the result. Run as written: no placeholders.
        case shell
        /// `text` (with `{{item}}`) for every item, in a pool of at most `concurrency` sessions at a time.
        case fanOut
        /// The results of the fan-out before it; with a `text`, an agent combines them (`{{results}}`).
        case join
    }

    /// Unique in its workflow: later steps refer to it (`{{steps.<id>.result}}`, `session`, `waitFor`).
    var id: String
    var kind: Kind
    var title: String = ""
    /// agent: the prompt · fanOut: the prompt for each item · join: the prompt that combines (empty: only collect) ·
    /// question: the question · shell: the command.
    var text: String = ""
    /// question: the answers to choose from (none: any text).
    var options: [String] = []
    /// question: answers that end the workflow there (a "No" at a gate).
    var stopOn: [String] = []
    /// fanOut: one session per item.
    var items: [String] = []
    /// fanOut: sessions at the same time.
    var concurrency: Int? = nil
    /// wait: the steps to wait for (empty: every earlier step that did not wait).
    var waitFor: [String] = []
    /// agent: go on in the session of this earlier step instead of a new one.
    var session: String? = nil
    /// agent, fanOut, join: each session in a new worktree of its own.
    var worktree = false
    /// agent, fanOut, join: the agent (`RunProvider.rawValue`) and model; nil is the workflow's.
    var agent: String? = nil
    var model: String? = nil
    /// agent, fanOut, join: read-only (Plan mode).
    var plan = false
    /// agent: the next step starts at once; a later wait step waits for this one.
    var noWait = false
    /// agent, fanOut, join: the JSON Schema the result must match (`OutputSchema`), as JSON text.
    var outputSchema: String? = nil

    init(id: String, kind: Kind, title: String = "", text: String = "") {
        self.id = id
        self.kind = kind
        self.title = title
        self.text = text
    }

    /// Starts agent sessions.
    var runsAgents: Bool { kind == .agent || kind == .fanOut || (kind == .join && !text.isEmpty) }

    /// What the step list shows: the title, else the start of its text.
    var displayTitle: String {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { return clean }
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let line = first.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return id }
        return line.count > 80 ? String(line.prefix(77)) + "…" : line
    }
}

enum AgentWorkflowLimits {
    static let maxSteps = 20
    static let maxItems = 12
    static let maxConcurrency = 4
    static let defaultConcurrency = 2
    static let maxOptions = 6
    /// A result kept on a step, and put into a later prompt, is cut to this many characters.
    static let resultLimit = 8_000
    /// Workflows running at the same time.
    static let maxActiveRuns = 4
}

// MARK: Running

/// One session of a step: the one of an agent step or a join, or one item of a fan-out.
struct AgentWorkflowTask: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case pending
        /// Asked to start; the session id comes next. A restart in between starts it again.
        case starting
        case running, done, failed

        var isTerminal: Bool { self == .done || self == .failed }
    }

    var item: String? = nil
    var prompt: String
    var status: Status = .pending
    var sessionID: UUID? = nil
    var result: String? = nil
    var error: String? = nil
}

struct AgentWorkflowStepState: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case pending, running
        /// A question waits for you.
        case waiting
        case done, failed, skipped

        var isTerminal: Bool { self == .done || self == .failed || self == .skipped }
    }

    var status: Status = .pending
    var tasks: [AgentWorkflowTask] = []
    /// The step's outcome: an agent's last message (or its typed result as JSON), your answer, a command's output.
    var result: String? = nil
    var error: String? = nil
    /// shell: where the command writes its exit code and its output (`AgentWorkflowShell`).
    var statusFile: String? = nil
    var outputFile: String? = nil
    var exitCode: Int? = nil
    var startedAt: Date? = nil
    var finishedAt: Date? = nil
}

/// A workflow being carried out: the workflow as it was when it started, and how far each step got.
struct AgentWorkflowRun: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        case running
        /// A question waits for you.
        case waiting
        case completed, failed, cancelled

        var isActive: Bool { self == .running || self == .waiting }
    }

    var id: UUID
    var workflow: AgentWorkflow
    /// Free text for `{{input}}`.
    var input: String
    /// Where its sessions and commands work.
    var folder: String
    var status: Status = .running
    var steps: [AgentWorkflowStepState]
    var createdAt: Date
    var updatedAt: Date
    /// Who started it, for its card: "You", a scheduled task, an agent's session.
    var startedBy: String = ""
    /// The session that called `workflow_run`: it is told when the workflow ends.
    var caller: UUID? = nil
    var callerTold = false
    /// The agent, mode and rights of its sessions.
    var provider: String
    var planOnly = false
    var permission: String
    var error: String? = nil

    init(id: UUID = UUID(), workflow: AgentWorkflow, input: String, folder: String, provider: String,
         permission: String, now: Date = Date()) {
        self.id = id
        self.workflow = workflow
        self.input = input
        self.folder = folder
        self.provider = provider
        self.permission = permission
        steps = workflow.steps.map { _ in AgentWorkflowStepState() }
        createdAt = now
        updatedAt = now
    }

    /// The step it is at: the first one that is not over yet (nil when every step is).
    var currentStep: Int? { steps.firstIndex { !$0.status.isTerminal } }

    /// Steps that are over, for "3 of 7".
    var finishedSteps: Int { steps.filter { $0.status.isTerminal }.count }

    /// The steps that wait for your answer.
    var waitingQuestions: [Int] {
        workflow.steps.indices.filter { workflow.steps[$0].kind == .question && steps[$0].status == .waiting }
    }

    /// Every session this run started, in order.
    var sessionIDs: [UUID] { steps.flatMap { $0.tasks.compactMap(\.sessionID) } }

    /// The id of an asked question, stable across restarts.
    func questionID(step: Int) -> String { id.uuidString.lowercased() + ":" + String(step) }
}

/// The steps of a workflow as a state machine: `advance` says what to do next, `apply` takes in what happened. Both only
/// change the run; the runner does the work (start a session, ask, run a command) and saves the run after each call.
enum AgentWorkflowEngine {
    enum Action: Equatable, Sendable {
        /// Start the session of a task (or go on in the session of `AgentWorkflowStep.session`), with this prompt.
        case startSession(step: Int, task: Int, prompt: String)
        /// Show the step's question.
        case ask(step: Int)
        /// Run the step's command.
        case runShell(step: Int, command: String)
        /// The run ended (completed, failed or stopped at a gate): tell whoever waits for it.
        case finished
    }

    enum Event: Equatable, Sendable {
        case sessionStarted(step: Int, task: Int, session: UUID)
        case sessionFailed(step: Int, task: Int, error: String)
        /// A task's session finished its work: `result` is its last message, or its typed result as JSON.
        case taskDone(step: Int, task: Int, result: String)
        case answered(step: Int, answer: String)
        case shellEnded(step: Int, exitCode: Int, output: String)
        /// Nook restarted while the command ran, and no exit code came.
        case shellInterrupted(step: Int)
        /// You skipped the command at the trust gate.
        case shellSkipped(step: Int)
        case cancel
    }

    /// Starts what can start now, and ends the run once every step is over. Call it after `apply` and after a restart.
    static func advance(_ run: inout AgentWorkflowRun, now: Date = Date()) -> [Action] {
        guard run.status.isActive else { return [] }
        var actions: [Action] = []
        var index = 0
        stepping: while index < run.steps.count {
            let step = run.workflow.steps[index]
            switch run.steps[index].status {
            case .done, .skipped:
                index += 1
                continue
            case .failed:
                fail(&run, run.steps[index].error ?? "Step \"\(step.displayTitle)\" failed.", now: now)
                return actions + [.finished]
            case .waiting:
                break stepping
            case .running:
                if step.kind == .fanOut { actions += fill(&run, step: index, now: now) }
                if step.kind == .wait {
                    actions += settleWait(&run, step: index, now: now)
                    if run.steps[index].status.isTerminal { continue stepping }
                }
                // A step that went on without waiting lets the next one start.
                if step.kind == .agent, step.noWait { index += 1; continue }
                break stepping
            case .pending:
                run.steps[index].startedAt = now
                switch step.kind {
                case .agent:
                    let prompt = render(step.text, run: run, before: index, item: nil)
                    run.steps[index].tasks = [AgentWorkflowTask(prompt: prompt + schemaNote(step))]
                    run.steps[index].status = .running
                    run.steps[index].tasks[0].status = .starting
                    actions.append(.startSession(step: index, task: 0, prompt: run.steps[index].tasks[0].prompt))
                    if step.noWait { index += 1; continue }
                    break stepping
                case .wait:
                    run.steps[index].status = .running
                    actions += settleWait(&run, step: index, now: now)
                    if run.steps[index].status.isTerminal { continue stepping }
                    break stepping
                case .question:
                    run.steps[index].status = .waiting
                    actions.append(.ask(step: index))
                    break stepping
                case .shell:
                    run.steps[index].status = .running
                    // Never filled in: a placeholder would put an agent's words into a command.
                    actions.append(.runShell(step: index, command: step.text))
                    break stepping
                case .fanOut:
                    run.steps[index].tasks = step.items.map { item in
                        AgentWorkflowTask(item: item, prompt: render(step.text, run: run, before: index, item: item) + schemaNote(step))
                    }
                    run.steps[index].status = .running
                    actions += fill(&run, step: index, now: now)
                    if run.steps[index].tasks.isEmpty { finishStep(&run, step: index, now: now); continue stepping }
                    break stepping
                case .join:
                    let results = collected(run, before: index)
                    if step.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        run.steps[index].result = results
                        run.steps[index].status = .done
                        run.steps[index].finishedAt = now
                        index += 1
                        continue stepping
                    }
                    var prompt = render(step.text, run: run, before: index, item: nil)
                    if !step.text.contains("{{results}}") { prompt += "\n\nResults:\n" + results }
                    run.steps[index].tasks = [AgentWorkflowTask(prompt: prompt.replacingOccurrences(of: "{{results}}", with: results) + schemaNote(step))]
                    run.steps[index].status = .running
                    run.steps[index].tasks[0].status = .starting
                    actions.append(.startSession(step: index, task: 0, prompt: run.steps[index].tasks[0].prompt))
                    break stepping
                }
            }
        }
        run.updatedAt = now
        if run.steps.allSatisfy({ $0.status == .done || $0.status == .skipped }) {
            run.status = .completed
            return actions + [.finished]
        }
        run.status = run.waitingQuestions.isEmpty ? .running : .waiting
        return actions
    }

    /// Takes in what happened, then starts what can start next.
    static func apply(_ event: Event, to run: inout AgentWorkflowRun, now: Date = Date()) -> [Action] {
        guard run.status.isActive else { return [] }
        switch event {
        case .cancel:
            run.status = .cancelled
            for index in run.steps.indices where !run.steps[index].status.isTerminal {
                run.steps[index].status = .skipped
                run.steps[index].finishedAt = now
            }
            run.updatedAt = now
            return [.finished]
        case .sessionStarted(let step, let task, let session):
            guard valid(run, step, task) else { return [] }
            run.steps[step].tasks[task].sessionID = session
            if !run.steps[step].tasks[task].status.isTerminal { run.steps[step].tasks[task].status = .running }
        case .sessionFailed(let step, let task, let error):
            guard valid(run, step, task), !run.steps[step].tasks[task].status.isTerminal else { return [] }
            run.steps[step].tasks[task].status = .failed
            run.steps[step].tasks[task].error = error
            taskEnded(&run, step: step, now: now)
        case .taskDone(let step, let task, let result):
            guard valid(run, step, task), !run.steps[step].tasks[task].status.isTerminal else { return [] }
            run.steps[step].tasks[task].status = .done
            run.steps[step].tasks[task].result = clip(result)
            taskEnded(&run, step: step, now: now)
        case .answered(let step, let answer):
            guard run.steps.indices.contains(step), run.steps[step].status == .waiting else { return [] }
            let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            run.steps[step].result = clean
            run.steps[step].status = .done
            run.steps[step].finishedAt = now
            let stops = run.workflow.steps[step].stopOn.contains { $0.compare(clean, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            if stops {
                for index in run.steps.indices where !run.steps[index].status.isTerminal {
                    run.steps[index].status = .skipped
                    run.steps[index].finishedAt = now
                }
            }
            if run.waitingQuestions.isEmpty { run.status = .running }
        case .shellEnded(let step, let exitCode, let output):
            guard run.steps.indices.contains(step), run.steps[step].status == .running else { return [] }
            run.steps[step].exitCode = exitCode
            run.steps[step].result = clip(output, keepingEnd: true)
            run.steps[step].finishedAt = now
            if exitCode == 0 {
                run.steps[step].status = .done
            } else {
                run.steps[step].status = .failed
                run.steps[step].error = "The command \"\(run.workflow.steps[step].displayTitle)\" ended with exit code \(exitCode)."
            }
        case .shellInterrupted(let step):
            guard run.steps.indices.contains(step), run.steps[step].status == .running else { return [] }
            run.steps[step].status = .failed
            run.steps[step].finishedAt = now
            run.steps[step].error = "Nook restarted while the command \"\(run.workflow.steps[step].displayTitle)\" ran; it did not report how it ended."
        case .shellSkipped(let step):
            guard run.steps.indices.contains(step), run.steps[step].status == .running else { return [] }
            run.steps[step].status = .failed
            run.steps[step].finishedAt = now
            run.steps[step].error = "The user did not allow the command \"\(run.workflow.steps[step].displayTitle)\"."
        }
        run.updatedAt = now
        return advance(&run, now: now)
    }

    /// After a restart: tasks that were asked to start but have no session yet start again (fan-out items go back in the
    /// pool), and the questions that waited are shown again. Sessions that run are followed again by the runner.
    static func resume(_ run: inout AgentWorkflowRun, now: Date = Date()) -> [Action] {
        guard run.status.isActive else { return [] }
        var actions: [Action] = []
        for step in run.steps.indices where run.steps[step].status == .running {
            for task in run.steps[step].tasks.indices
            where run.steps[step].tasks[task].status == .starting && run.steps[step].tasks[task].sessionID == nil {
                if run.workflow.steps[step].kind == .fanOut {
                    run.steps[step].tasks[task].status = .pending
                } else {
                    actions.append(.startSession(step: step, task: task, prompt: run.steps[step].tasks[task].prompt))
                }
            }
        }
        for step in run.waitingQuestions { actions.append(.ask(step: step)) }
        return actions + advance(&run, now: now)
    }

    // MARK: Steps

    /// Starts pending fan-out items while fewer than the step's concurrency run.
    private static func fill(_ run: inout AgentWorkflowRun, step: Int, now: Date) -> [Action] {
        let limit = concurrency(run.workflow.steps[step])
        var actions: [Action] = []
        var active = run.steps[step].tasks.filter { $0.status == .starting || $0.status == .running }.count
        for task in run.steps[step].tasks.indices where run.steps[step].tasks[task].status == .pending {
            guard active < limit else { break }
            run.steps[step].tasks[task].status = .starting
            active += 1
            actions.append(.startSession(step: step, task: task, prompt: run.steps[step].tasks[task].prompt))
        }
        return actions
    }

    static func concurrency(_ step: AgentWorkflowStep) -> Int {
        min(AgentWorkflowLimits.maxConcurrency, max(1, step.concurrency ?? AgentWorkflowLimits.defaultConcurrency))
    }

    /// A wait step is over once the steps it waits for are; it fails when one of them failed.
    private static func settleWait(_ run: inout AgentWorkflowRun, step: Int, now: Date) -> [Action] {
        let targets = waitTargets(run.workflow, step: step)
        let states = targets.map { run.steps[$0].status }
        if let failed = targets.first(where: { run.steps[$0].status == .failed }) {
            run.steps[step].status = .failed
            run.steps[step].error = run.steps[failed].error ?? "Step \"\(run.workflow.steps[failed].displayTitle)\" failed."
            run.steps[step].finishedAt = now
        } else if states.allSatisfy({ $0 == .done || $0 == .skipped }) {
            run.steps[step].status = .done
            run.steps[step].result = targets.compactMap { run.steps[$0].result }.joined(separator: "\n\n")
            run.steps[step].finishedAt = now
        }
        return []
    }

    /// The steps a wait step waits for: the ones it names, else every earlier agent step that went on without waiting.
    static func waitTargets(_ workflow: AgentWorkflow, step: Int) -> [Int] {
        let earlier = Array(workflow.steps.prefix(step).enumerated())
        let named = workflow.steps[step].waitFor
        if named.isEmpty { return earlier.filter { $0.element.kind == .agent && $0.element.noWait }.map(\.offset) }
        return earlier.filter { named.contains($0.element.id) }.map(\.offset)
    }

    /// A task ended: once every task of its step has, the step is done (or failed, when one failed).
    private static func taskEnded(_ run: inout AgentWorkflowRun, step: Int, now: Date) {
        guard run.steps[step].tasks.allSatisfy({ $0.status.isTerminal }) else { return }
        finishStep(&run, step: step, now: now)
    }

    private static func finishStep(_ run: inout AgentWorkflowRun, step: Int, now: Date) {
        let tasks = run.steps[step].tasks
        run.steps[step].finishedAt = now
        if let failed = tasks.first(where: { $0.status == .failed }) {
            run.steps[step].status = .failed
            let which = failed.item.map { " (\($0))" } ?? ""
            run.steps[step].error = "Step \"\(run.workflow.steps[step].displayTitle)\"\(which) failed: \(failed.error ?? "the session failed")"
            return
        }
        run.steps[step].status = .done
        if run.workflow.steps[step].kind == .fanOut {
            run.steps[step].result = clip(fanOutResults(tasks))
        } else {
            run.steps[step].result = tasks.first?.result
        }
    }

    /// A fan-out's results: a JSON array when every result is JSON (typed results), else each under its item.
    static func fanOutResults(_ tasks: [AgentWorkflowTask]) -> String {
        let values = tasks.compactMap { $0.result.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } }
        if values.count == tasks.count, !tasks.isEmpty {
            let text = OutputSchema.text(values)
            if !text.isEmpty { return text }
        }
        return tasks.map { "## \($0.item ?? "")\n\n\($0.result ?? "")" }.joined(separator: "\n\n")
    }

    /// The results a join collects: those of the latest fan-out before it.
    static func collected(_ run: AgentWorkflowRun, before step: Int) -> String {
        guard let fan = run.workflow.steps.prefix(step).lastIndex(where: { $0.kind == .fanOut }) else { return "" }
        return run.steps[fan].result ?? fanOutResults(run.steps[fan].tasks)
    }

    private static func fail(_ run: inout AgentWorkflowRun, _ error: String, now: Date) {
        run.status = .failed
        run.error = error
        for index in run.steps.indices where !run.steps[index].status.isTerminal {
            run.steps[index].status = .skipped
            run.steps[index].finishedAt = now
        }
        run.updatedAt = now
    }

    private static func valid(_ run: AgentWorkflowRun, _ step: Int, _ task: Int) -> Bool {
        run.steps.indices.contains(step) && run.steps[step].tasks.indices.contains(task)
    }

    // MARK: Prompts

    /// Fills in `{{input}}`, `{{item}}` and `{{steps.<id>.result}}` (also `{{steps.<id>}}`) from earlier steps.
    static func render(_ template: String, run: AgentWorkflowRun, before step: Int, item: String?) -> String {
        var text = template.replacingOccurrences(of: "{{input}}", with: run.input)
        if let item { text = text.replacingOccurrences(of: "{{item}}", with: item) }
        for (index, earlier) in run.workflow.steps.prefix(step).enumerated() {
            let value = clip(run.steps[index].result ?? "")
            text = text.replacingOccurrences(of: "{{steps.\(earlier.id).result}}", with: value)
                .replacingOccurrences(of: "{{steps.\(earlier.id)}}", with: value)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func schemaNote(_ step: AgentWorkflowStep) -> String {
        guard let schema = step.outputSchema, !schema.isEmpty else { return "" }
        return "\n\n" + OutputSchema.instruction(schema)
    }

    static func clip(_ text: String, keepingEnd: Bool = false) -> String {
        let limit = AgentWorkflowLimits.resultLimit
        guard text.count > limit else { return text }
        return keepingEnd ? "…" + String(text.suffix(limit - 1)) : String(text.prefix(limit - 1)) + "…"
    }
}

// MARK: Reading a workflow

/// A workflow written as JSON: by an agent (`workflow_run`), in a project's `nook.json` (`"workflows"`), or by you.
///
///     {"name": "Ship it", "steps": [
///       {"id": "plan", "prompt": "Plan {{input}}", "output_schema": {"type": "object", …}},
///       {"id": "go", "ask": "Build it?", "options": ["Yes", "No"], "stop_on": ["No"]},
///       {"id": "build", "prompt": "Build: {{steps.plan.result}}", "worktree": true},
///       {"shell": "npm test"},
///       {"id": "review", "fan_out": ["security", "performance"], "prompt": "Review {{item}}", "concurrency": 2},
///       {"join": "Combine the reviews: {{results}}"}]}
/// Why a workflow cannot run, in words for the agent or person who wrote it.
struct AgentWorkflowProblem: Error, Equatable, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
}

enum AgentWorkflowParser {
    static func parse(_ object: [String: Any], origin: AgentWorkflow.Origin, id: UUID = UUID()) -> Result<AgentWorkflow, AgentWorkflowProblem> {
        let name = ((object["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let list = object["steps"] as? [Any], !list.isEmpty else { return .failure(AgentWorkflowProblem("A workflow needs steps: a list of 1 to \(AgentWorkflowLimits.maxSteps).")) }
        guard list.count <= AgentWorkflowLimits.maxSteps else { return .failure(AgentWorkflowProblem("A workflow has at most \(AgentWorkflowLimits.maxSteps) steps.")) }
        var steps: [AgentWorkflowStep] = []
        for (index, raw) in list.enumerated() {
            guard let item = raw as? [String: Any] else { return .failure(AgentWorkflowProblem("Step \(index + 1) is not an object.")) }
            switch step(item, index: index) {
            case .success(let step): steps.append(step)
            case .failure(let error): return .failure(AgentWorkflowProblem("Step \(index + 1): \(error.message)"))
            }
        }
        let workflow = AgentWorkflow(id: id, name: name.isEmpty ? "Workflow" : String(name.prefix(80)), steps: steps, origin: origin)
        if let problem = problems(workflow).first { return .failure(AgentWorkflowProblem(problem)) }
        return .success(workflow)
    }

    /// A workflow in the shape `parse` reads, for editing it as JSON (Settings › Automation › Workflows).
    static func object(_ workflow: AgentWorkflow) -> [String: Any] {
        let steps = workflow.steps.map { step -> [String: Any] in
            var item: [String: Any] = ["id": step.id]
            if !step.title.isEmpty { item["title"] = step.title }
            switch step.kind {
            case .agent: item["prompt"] = step.text
            case .wait: item["wait"] = step.waitFor
            case .question:
                item["ask"] = step.text
                if !step.options.isEmpty { item["options"] = step.options }
                if !step.stopOn.isEmpty { item["stop_on"] = step.stopOn }
            case .shell: item["shell"] = step.text
            case .fanOut:
                item["fan_out"] = step.items
                if step.text != "{{item}}" { item["prompt"] = step.text }
                if let concurrency = step.concurrency { item["concurrency"] = concurrency }
            case .join: item["join"] = step.text
            }
            if let session = step.session { item["session"] = session }
            if step.worktree { item["worktree"] = true }
            if let agent = step.agent { item["agent"] = agent }
            if let model = step.model { item["model"] = model }
            if step.plan { item["plan"] = true }
            if step.noWait { item["no_wait"] = true }
            if let schema = step.outputSchema.flatMap(OutputSchema.schema(fromText:)) { item["output_schema"] = schema }
            return item
        }
        return ["name": workflow.name, "steps": steps]
    }

    /// The same as pretty JSON text.
    static func text(_ workflow: AgentWorkflow) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object(workflow),
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Every workflow in a project's nook.json (`"workflows": [...]`), the ones that do not read left out.
    static func project(_ data: Data) -> [AgentWorkflow] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["workflows"] as? [[String: Any]] else { return [] }
        return list.prefix(20).compactMap { object in
            // A stable id per name, so a project's workflow keeps its id between reads.
            let name = (object["name"] as? String) ?? ""
            guard case .success(let workflow) = parse(object, origin: .project, id: stableID(name)) else { return nil }
            return workflow
        }
    }

    /// The same UUID for the same name (a project's workflows have no id of their own).
    static func stableID(_ name: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        var hash: UInt64 = 0xcbf29ce484222325
        for (offset, byte) in ("nook.workflow." + name).utf8.enumerated() {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            bytes[offset % 16] ^= UInt8(truncatingIfNeeded: hash >> 24)
        }
        for index in 0..<8 { bytes[8 + index] ^= UInt8(truncatingIfNeeded: hash >> (index * 8)) }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func string(_ raw: Any?) -> String { ((raw as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func strings(_ raw: Any?) -> [String] {
        ((raw as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func step(_ item: [String: Any], index: Int) -> Result<AgentWorkflowStep, AgentWorkflowProblem> {
        var id = string(item["id"])
        if id.isEmpty { id = "step\(index + 1)" }
        let kind: AgentWorkflowStep.Kind
        var text = ""
        if item["ask"] != nil {
            kind = .question
            text = string(item["ask"])
        } else if item["shell"] != nil {
            kind = .shell
            text = string(item["shell"])
        } else if item["fan_out"] != nil {
            kind = .fanOut
            text = string(item["prompt"])
        } else if item["join"] != nil {
            kind = .join
            text = item["join"] as? String ?? ""
        } else if item["wait"] != nil {
            kind = .wait
        } else if item["prompt"] != nil {
            kind = .agent
            text = string(item["prompt"])
        } else {
            return .failure(AgentWorkflowProblem("give one of prompt, ask, shell, fan_out, join or wait."))
        }
        var step = AgentWorkflowStep(id: id, kind: kind, title: String(string(item["title"]).prefix(80)), text: text.trimmingCharacters(in: .whitespacesAndNewlines))
        step.options = strings(item["options"])
        step.stopOn = strings(item["stop_on"])
        step.items = strings(item["fan_out"])
        if kind == .fanOut, step.text.isEmpty { step.text = "{{item}}" }
        step.concurrency = item["concurrency"] as? Int
        step.waitFor = strings(item["wait"])
        if let session = item["session"] as? String, !session.isEmpty { step.session = session }
        step.worktree = (item["worktree"] as? Bool) ?? false
        step.agent = (item["agent"] as? String).map { $0.lowercased() }
        step.model = item["model"] as? String
        step.plan = (item["plan"] as? Bool) ?? false
        step.noWait = (item["no_wait"] as? Bool) ?? false
        switch OutputSchema.parse(item["output_schema"]) {
        case .failure(let failure): return .failure(AgentWorkflowProblem(failure.message))
        case .success(let schema): step.outputSchema = schema.map { OutputSchema.text($0) }
        }
        return .success(step)
    }

    /// What is wrong with a workflow; empty when it can run.
    static func problems(_ workflow: AgentWorkflow) -> [String] {
        var found: [String] = []
        if workflow.steps.isEmpty { found.append("A workflow needs at least one step.") }
        if workflow.steps.count > AgentWorkflowLimits.maxSteps { found.append("A workflow has at most \(AgentWorkflowLimits.maxSteps) steps.") }
        var seen: [String: AgentWorkflowStep.Kind] = [:]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        for (index, step) in workflow.steps.enumerated() {
            let label = "Step \(index + 1) (\(step.id))"
            if step.id.isEmpty || step.id.unicodeScalars.contains(where: { !allowed.contains($0) }) {
                found.append("\(label): an id has only letters, digits, - and _.")
            }
            if seen[step.id] != nil { found.append("\(label): the id is used twice.") }
            switch step.kind {
            case .agent:
                if step.text.isEmpty { found.append("\(label): the prompt is empty.") }
                if let session = step.session {
                    if seen[session] == nil { found.append("\(label): session must name an earlier step.") }
                    else if seen[session] != .agent { found.append("\(label): session must name an earlier agent step.") }
                }
            case .wait:
                for target in step.waitFor where seen[target] == nil { found.append("\(label): waits for \"\(target)\", which is not an earlier step.") }
            case .question:
                if step.text.isEmpty { found.append("\(label): the question is empty.") }
                if step.options.count > AgentWorkflowLimits.maxOptions { found.append("\(label): at most \(AgentWorkflowLimits.maxOptions) options.") }
                if step.options.count == 1 { found.append("\(label): give two options or more, or none for a free answer.") }
            case .shell:
                if step.text.isEmpty { found.append("\(label): the command is empty.") }
            case .fanOut:
                if step.items.isEmpty { found.append("\(label): fan_out needs a list of items.") }
                if step.items.count > AgentWorkflowLimits.maxItems { found.append("\(label): at most \(AgentWorkflowLimits.maxItems) items.") }
                if let limit = step.concurrency, limit < 1 || limit > AgentWorkflowLimits.maxConcurrency {
                    found.append("\(label): concurrency is 1 to \(AgentWorkflowLimits.maxConcurrency).")
                }
            case .join:
                if !seen.values.contains(.fanOut) { found.append("\(label): a join needs a fan_out before it.") }
            }
            if let schema = step.outputSchema, OutputSchema.schema(fromText: schema) == nil {
                found.append("\(label): output_schema is not a JSON Schema object.")
            }
            seen[step.id] = step.kind
        }
        return found
    }
}

// MARK: Shell steps

enum AgentWorkflowShell {
    /// The command a shell step runs in its terminal: the output shows there and goes to `outputFile`, and the exit code
    /// goes to `statusFile` once it ended. Run by `/bin/sh` (whatever the login shell is), the command itself in a
    /// subshell so its `exit` still reports.
    static func command(_ command: String, statusFile: String, outputFile: String) -> String {
        let script = "( (\n" + command + "\n) 2>&1; printf '%s' \"$?\" > " + ProjectScripts.quote(statusFile) + " ) | tee "
            + ProjectScripts.quote(outputFile) + "\nexit \"$(cat " + ProjectScripts.quote(statusFile) + " 2>/dev/null || echo 1)\""
        return "/bin/sh -c " + ProjectScripts.quote(script)
    }

    /// The exit code the command wrote; nil while it runs.
    static func exitCode(_ data: Data?) -> Int? {
        guard let data, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let code = Int(text) else { return nil }
        return code
    }
}

// MARK: Keeping workflows on disk

/// Your saved workflows, in one JSON file.
struct AgentWorkflowLibrary {
    let fileURL: URL

    func load() -> [AgentWorkflow] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder.workflow.decode([AgentWorkflow].self, from: data)) ?? []
    }

    func save(_ workflows: [AgentWorkflow]) {
        guard let data = try? JSONEncoder.workflow.encode(workflows) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic])
    }
}

/// Every run of a workflow, one JSON file each, written after every step so a restart goes on where it was.
struct AgentWorkflowRunStore {
    let directory: URL
    /// Finished runs older than this are removed when the runs are read.
    static let keepFinished: TimeInterval = 14 * 24 * 3600
    /// At most this many finished runs are kept.
    static let maxFinished = 50

    func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".json") }

    func save(_ run: AgentWorkflowRun) {
        guard let data = try? JSONEncoder.workflow.encode(run) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(run.id), options: [.atomic])
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    /// Every run, newest first; old finished ones are removed on the way.
    func loadAll(now: Date = Date()) -> [AgentWorkflowRun] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var runs = files.filter { $0.pathExtension == "json" }.compactMap { url -> AgentWorkflowRun? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder.workflow.decode(AgentWorkflowRun.self, from: data)
        }.sorted { $0.createdAt > $1.createdAt }
        var finished = 0
        runs = runs.filter { run in
            guard !run.status.isActive else { return true }
            finished += 1
            if finished > Self.maxFinished || now.timeIntervalSince(run.updatedAt) > Self.keepFinished {
                delete(run.id)
                return false
            }
            return true
        }
        return runs
    }
}

extension JSONEncoder {
    static var workflow: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var workflow: JSONDecoder { JSONDecoder() }
}

// MARK: Reporting

/// A run in words for the agent that started it (`workflow_run`) and for its card.
enum AgentWorkflowReport {
    /// The tool result: the run's state, its current step, and every step with its outcome.
    static func json(_ run: AgentWorkflowRun, waitTimedOut: Bool = false) -> String {
        var object: [String: Any] = [
            "runId": run.id.uuidString.lowercased(),
            "workflow": run.workflow.name,
            "status": run.status.rawValue,
            "progress": "\(run.finishedSteps)/\(run.steps.count)"
        ]
        if waitTimedOut { object["waitTimedOut"] = true }
        if let current = run.currentStep { object["currentStep"] = run.workflow.steps[current].id }
        if let error = run.error { object["error"] = error }
        object["steps"] = run.workflow.steps.indices.map { index -> [String: Any] in
            let step = run.workflow.steps[index]
            let state = run.steps[index]
            var item: [String: Any] = ["id": step.id, "kind": step.kind.rawValue, "status": state.status.rawValue]
            if let result = state.result, !result.isEmpty {
                item["result"] = (try? JSONSerialization.jsonObject(with: Data(result.utf8))) ?? result
            }
            if let error = state.error { item["error"] = error }
            let sessions = state.tasks.compactMap { $0.sessionID?.uuidString.lowercased() }
            if !sessions.isEmpty { item["sessions"] = sessions }
            if step.kind == .question, state.status == .waiting {
                item["question"] = step.text
                item["options"] = step.options
            }
            return item
        }
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? run.status.rawValue
    }

    /// The message that tells the calling session the run ended: everything it needs, so it has no reason to ask again.
    static func wakeMessage(_ run: AgentWorkflowRun) -> String {
        "Workflow \"\(run.workflow.name)\" (\(run.id.uuidString.lowercased())) \(run.status.rawValue).\n\n" + json(run)
    }

    /// The steps as a list, for the approval card.
    static func outline(_ workflow: AgentWorkflow) -> String {
        workflow.steps.enumerated().map { index, step in
            let kind: String
            switch step.kind {
            case .agent: kind = step.session.map { "prompt in the session of \($0)" } ?? (step.worktree ? "prompt in a new worktree" : "prompt")
            case .wait: kind = "wait"
            case .question: kind = "ask you"
            case .shell: kind = "run `\(step.text)`"
            case .fanOut: kind = "\(step.items.count) parallel prompts (\(AgentWorkflowEngine.concurrency(step)) at a time)"
            case .join: kind = step.text.isEmpty ? "collect results" : "combine results"
            }
            let text = step.kind == .shell ? "" : ": " + step.displayTitle
            return "\(index + 1). \(kind)\(text)"
        }.joined(separator: "\n")
    }
}
