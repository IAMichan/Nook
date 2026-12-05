import Foundation

/// Carries out workflows (`AgentWorkflowEngine`) with the app's sessions, terminals and approvals, and keeps every run on
/// disk after each step (`AgentWorkflowRunStore`), so a run goes on after Nook restarts: sessions that ran are followed
/// again, questions show again, a command that was cut off fails with a note instead of running twice.
///
/// It only looks at its sessions while a run is active (every 1.5 s); idle, it does nothing.
@MainActor
final class AgentWorkflowRunner: ObservableObject {
    static let shared = AgentWorkflowRunner()

    /// Every run, newest first.
    @Published private(set) var runs: [AgentWorkflowRun] = []
    /// Your saved workflows (Settings › Workflows).
    @Published private(set) var workflows: [AgentWorkflow] = []

    private let store: AgentWorkflowRunStore
    private let library: AgentWorkflowLibrary
    private let shellDirectory: URL
    private weak var workspace: WorkspaceManager?
    /// The account a new session of `provider` in `folder` runs on (set by the app).
    var profileFor: ((RunProvider, String) -> String)?
    /// The activity log: tool, arguments, result (set by the app).
    var onAudit: ((String, String, String) -> Void)?
    /// A run ended or asks something: the app tells you (set by the app).
    var onAttention: ((AgentWorkflowRun) -> Void)?

    private var ticker: Task<Void, Never>?
    /// A command's terminal, while this run of Nook started it: whether it is still open.
    private var shellOpen: [String: @MainActor () -> Bool] = [:]
    /// A step that goes on in an earlier step's session: how many of your messages that session had when the prompt went
    /// out, so the turn before it is not taken for the answer.
    private var continuedBaseline: [UUID: Int] = [:]
    private var attached = false

    init(directory: URL = NookPaths.supportDirectory.appendingPathComponent("workflows", isDirectory: true)) {
        store = AgentWorkflowRunStore(directory: directory.appendingPathComponent("runs", isDirectory: true))
        library = AgentWorkflowLibrary(fileURL: directory.appendingPathComponent("library.json"))
        shellDirectory = directory.appendingPathComponent("shell", isDirectory: true)
    }

    /// Starts following the runs kept on disk: the ones that were active go on.
    func attach(_ workspace: WorkspaceManager) {
        self.workspace = workspace
        guard !attached else { return }
        attached = true
        workflows = library.load()
        runs = store.loadAll()
        for run in runs where run.status.isActive { resume(run.id) }
        ensureTicking()
    }

    // MARK: Library

    func save(_ workflow: AgentWorkflow) {
        var workflow = workflow
        workflow.origin = .user
        workflow.updatedAt = Date()
        if let index = workflows.firstIndex(where: { $0.id == workflow.id }) {
            workflows[index] = workflow
        } else {
            workflows.append(workflow)
        }
        library.save(workflows)
    }

    func delete(_ id: UUID) {
        workflows.removeAll { $0.id == id }
        library.save(workflows)
    }

    /// The workflows of the project a folder belongs to (`"workflows"` in its nook.json).
    func projectWorkflows(folder: String) -> [AgentWorkflow] {
        guard !folder.isEmpty else { return [] }
        let file = URL(fileURLWithPath: folder).appendingPathComponent(ProjectScripts.fileName)
        guard let data = try? Data(contentsOf: file) else { return [] }
        return AgentWorkflowParser.project(data)
    }

    /// A workflow by name: yours first, then the folder's project.
    func workflow(named name: String, folder: String) -> AgentWorkflow? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        func same(_ workflow: AgentWorkflow) -> Bool { workflow.name.compare(clean, options: [.caseInsensitive]) == .orderedSame }
        return workflows.first(where: same) ?? projectWorkflows(folder: folder).first(where: same)
    }

    // MARK: Runs

    func run(_ id: UUID) -> AgentWorkflowRun? { runs.first { $0.id == id } }

    var activeRuns: [AgentWorkflowRun] { runs.filter { $0.status.isActive } }

    /// Every question a run waits on, oldest run first.
    var pendingQuestions: [(run: AgentWorkflowRun, step: Int)] {
        runs.reversed().flatMap { run in run.waitingQuestions.map { (run, $0) } }
    }

    enum StartError: LocalizedError {
        case tooMany, notRunnable(String), noFolder

        var errorDescription: String? {
            switch self {
            case .tooMany: return "\(AgentWorkflowLimits.maxActiveRuns) workflows are running already. Wait for one to end."
            case .notRunnable(let problem): return problem
            case .noFolder: return "A workflow needs a folder to work in."
            }
        }
    }

    /// Starts a run of `workflow` in `folder`. Its sessions use `provider` (unless a step names another agent) with
    /// `permission`, never more.
    @discardableResult
    func start(_ workflow: AgentWorkflow, input: String, folder: String, provider: RunProvider, permission: PermissionPolicy,
               planOnly: Bool = false, startedBy: String, caller: UUID? = nil) throws -> UUID {
        guard activeRuns.count < AgentWorkflowLimits.maxActiveRuns else { throw StartError.tooMany }
        if let problem = AgentWorkflowParser.problems(workflow).first { throw StartError.notRunnable(problem) }
        let clean = WorkspacePathPolicy.normalize((folder as NSString).expandingTildeInPath)
        guard !clean.isEmpty else { throw StartError.noFolder }
        var run = AgentWorkflowRun(workflow: workflow, input: input, folder: clean, provider: provider.rawValue,
                                   permission: permission.rawValue)
        run.planOnly = planOnly
        run.startedBy = startedBy
        run.caller = caller
        runs.insert(run, at: 0)
        store.save(run)
        onAudit?("workflow_run", "\(workflow.name) · \(clean)", startedBy)
        mutate(run.id) { AgentWorkflowEngine.advance(&$0) }
        ensureTicking()
        return run.id
    }

    /// Your answer to a run's question.
    func answer(_ runID: UUID, step: Int, answer: String) {
        guard let run = run(runID), run.waitingQuestions.contains(step) else { return }
        onAudit?("workflow_answer", "\(run.workflow.name) · \(run.workflow.steps[step].text)", answer)
        mutate(runID) { AgentWorkflowEngine.apply(.answered(step: step, answer: answer), to: &$0) }
        ensureTicking()
    }

    /// Stops a run and the sessions it still has working.
    func cancel(_ runID: UUID) {
        guard let run = run(runID), run.status.isActive else { return }
        for step in run.steps where step.status == .running {
            for task in step.tasks where task.status == .running {
                if let id = task.sessionID, workspace?.run(id)?.status.isActive == true { workspace?.stop(id) }
            }
        }
        onAudit?("workflow_cancel", run.workflow.name, "gestopt")
        mutate(runID) { AgentWorkflowEngine.apply(.cancel, to: &$0) }
    }

    /// Removes an ended run from the list and from disk.
    func remove(_ runID: UUID) {
        guard let run = run(runID), !run.status.isActive else { return }
        runs.removeAll { $0.id == runID }
        store.delete(runID)
    }

    // MARK: Driving

    private func resume(_ id: UUID) {
        guard let run = run(id) else { return }
        // A command whose terminal went with the last Nook: its exit code if it wrote one, else it was cut off.
        for (index, step) in run.steps.enumerated() where step.status == .running && run.workflow.steps[index].kind == .shell {
            if let code = AgentWorkflowShell.exitCode(step.statusFile.flatMap { FileManager.default.contents(atPath: $0) }) {
                mutate(id) { AgentWorkflowEngine.apply(.shellEnded(step: index, exitCode: code, output: Self.output(step)), to: &$0) }
            } else if step.statusFile != nil {
                mutate(id) { AgentWorkflowEngine.apply(.shellInterrupted(step: index), to: &$0) }
            } else {
                // Not started yet (it waited at the trust gate): ask again.
                perform([.runShell(step: index, command: run.workflow.steps[index].text)], runID: id)
            }
        }
        mutate(id) { AgentWorkflowEngine.resume(&$0) }
    }

    /// Changes a run, saves it, and does what the engine asks next.
    private func mutate(_ id: UUID, _ change: (inout AgentWorkflowRun) -> [AgentWorkflowEngine.Action]) {
        guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
        var run = runs[index]
        let wasWaiting = !run.waitingQuestions.isEmpty
        let actions = change(&run)
        guard run != runs[index] || !actions.isEmpty else { return }
        runs[index] = run
        store.save(run)
        if !wasWaiting, !run.waitingQuestions.isEmpty { onAttention?(run) }
        perform(actions, runID: id)
    }

    private func perform(_ actions: [AgentWorkflowEngine.Action], runID: UUID) {
        for action in actions {
            switch action {
            case .startSession(let step, let task, let prompt):
                Task { await self.startSession(runID, step: step, task: task, prompt: prompt) }
            case .ask:
                // Shown from `pendingQuestions` (the panel's corner and the run's card); nothing to start.
                break
            case .runShell(let step, let command):
                Task { await self.runShell(runID, step: step, command: command) }
            case .finished:
                finished(runID)
            }
        }
    }

    private func startSession(_ runID: UUID, step: Int, task: Int, prompt: String) async {
        guard let workspace, let run = run(runID), run.workflow.steps.indices.contains(step) else { return }
        let spec = run.workflow.steps[step]
        // Going on in an earlier step's session.
        if let earlier = spec.session, let source = run.workflow.steps.firstIndex(where: { $0.id == earlier }),
           let session = run.steps[source].tasks.first?.sessionID, workspace.run(session) != nil {
            workspace.setOutputContract(session, schema: spec.outputSchema)
            continuedBaseline[session] = userMessages(session)
            guard workspace.deliver(session, text: prompt, mode: .queue, origin: nil) != nil else {
                mutate(runID) { AgentWorkflowEngine.apply(.sessionFailed(step: step, task: task, error: "The session of \(earlier) could not take the prompt."), to: &$0) }
                return
            }
            mutate(runID) { AgentWorkflowEngine.apply(.sessionStarted(step: step, task: task, session: session), to: &$0) }
            return
        }
        let provider = spec.agent.flatMap { name in
            RunProvider.allCases.first { $0.rawValue == name || $0.displayName.lowercased() == name }
        } ?? RunProvider(rawValue: run.provider) ?? workspace.settings.defaultProvider
        guard workspace.executable(provider) != nil else {
            mutate(runID) { AgentWorkflowEngine.apply(.sessionFailed(step: step, task: task, error: "\(provider.displayName) is not installed."), to: &$0) }
            return
        }
        var config = NewRunConfig()
        let item = run.steps[step].tasks.indices.contains(task) ? run.steps[step].tasks[task].item : nil
        config.title = [run.workflow.name, spec.displayTitle, item].compactMap { $0 }.joined(separator: " · ")
        config.task = prompt
        config.provider = provider
        config.profileID = profileFor?(provider, run.folder) ?? provider.rawValue
        let defaults = workspace.settings.composerDefaults(for: run.folder)
        config.model = spec.model ?? defaults.model(for: provider)
        config.mode = (run.planOnly || spec.plan) && provider.capabilities.planMode ? .plan : .agent
        let wanted = PermissionPolicy(rawValue: run.permission) ?? .ask
        config.permission = provider.capabilities.policies.filter { $0.rank <= wanted.rank }.max { $0.rank < $1.rank } ?? .ask
        config.startedBy = tr("workflow.event.startedBy", run.workflow.name)
        config.outputContract = spec.outputSchema.map(OutputContract.init(schema:))
        config.projectPath = run.folder
        if spec.worktree {
            config.isolation = .worktree
            config.branchName = WorktreeNaming.branchName(task: config.title, id: UUID())
            let git = workspace.gitService
            let folder = run.folder
            config.baseBranch = await Task.detached(priority: .userInitiated) { git?.currentBranch(folder) ?? "" }.value
        } else {
            config.isolation = .folder
        }
        do {
            // The workflow asked for these sessions side by side in its folder: several agents there is the point.
            let id = try await workspace.start(config, allowSharedFolder: true)
            mutate(runID) { AgentWorkflowEngine.apply(.sessionStarted(step: step, task: task, session: id), to: &$0) }
            ensureTicking()
        } catch {
            mutate(runID) { AgentWorkflowEngine.apply(.sessionFailed(step: step, task: task, error: error.localizedDescription), to: &$0) }
        }
    }

    private func runShell(_ runID: UUID, step: Int, command: String) async {
        guard let workspace, let run = run(runID) else { return }
        let spec = run.workflow.steps[step]
        let script = ProjectScript(id: "workflow-\(spec.id)", name: spec.displayTitle, command: command,
                                   runOnWorktreeCreate: false, previewURL: nil, autoOpenPreview: false)
        // Your own workflow's commands are yours; a project's or an agent's pass the nook.json trust gate.
        if run.workflow.origin != .user {
            let project = ProjectScriptTrust.projectKey(folder: run.folder)
            let answer = await ProjectScriptApprovals.shared.allowed([script], folder: run.folder, project: project,
                                                                     purpose: .workflow)
            guard answer.skipped.isEmpty else {
                mutate(runID) { AgentWorkflowEngine.apply(.shellSkipped(step: step), to: &$0) }
                return
            }
        }
        guard self.run(runID)?.status.isActive == true else { return }
        try? FileManager.default.createDirectory(at: shellDirectory, withIntermediateDirectories: true)
        let base = shellDirectory.appendingPathComponent("\(runID.uuidString.lowercased())-\(step)")
        let status = base.appendingPathExtension("status").path
        let output = base.appendingPathExtension("out").path
        try? FileManager.default.removeItem(atPath: status)
        mutate(runID) { run in
            run.steps[step].statusFile = status
            run.steps[step].outputFile = output
            return []
        }
        let title = run.workflow.name + " · " + spec.displayTitle
        guard let open = workspace.runScript?(run.folder, AgentWorkflowShell.command(command, statusFile: status, outputFile: output), title) else {
            mutate(runID) { AgentWorkflowEngine.apply(.shellInterrupted(step: step), to: &$0) }
            return
        }
        shellOpen["\(runID)-\(step)"] = open
        onAudit?("workflow_shell", "\(run.folder) · \(command)", "gestart")
        ensureTicking()
    }

    private func finished(_ runID: UUID) {
        guard let run = run(runID) else { return }
        onAudit?("workflow_run", run.workflow.name, run.status.rawValue)
        onAttention?(run)
        // The session that started it hears how it ended, once, in its own conversation.
        guard let caller = run.caller, !run.callerTold, let workspace, let parent = workspace.run(caller),
              !parent.archived, parent.status != .stopped else { return }
        if let index = runs.firstIndex(where: { $0.id == runID }) {
            runs[index].callerTold = true
            store.save(runs[index])
        }
        let text = AgentWorkflowReport.wakeMessage(run)
        if parent.status.isActive || !workspace.send(caller, text: text, origin: .notice) {
            workspace.enqueue(caller, text: text, origin: .notice)
        }
    }

    // MARK: Following sessions and commands

    private func ensureTicking() {
        guard ticker == nil, !activeRuns.isEmpty else { return }
        ticker = Task { [weak self] in
            while let self, !Task.isCancelled, !self.activeRuns.isEmpty {
                self.tick()
                try? await Task.sleep(for: .milliseconds(1500))
            }
            self?.ticker = nil
        }
    }

    private func tick() {
        guard let workspace else { return }
        for run in activeRuns {
            for (index, step) in run.steps.enumerated() where step.status == .running {
                if run.workflow.steps[index].kind == .shell {
                    checkShell(run, step: index)
                    continue
                }
                for (number, task) in step.tasks.enumerated() where task.status == .running {
                    guard let id = task.sessionID else { continue }
                    guard let session = workspace.run(id) else {
                        mutate(run.id) { AgentWorkflowEngine.apply(.sessionFailed(step: index, task: number, error: "The session is gone."), to: &$0) }
                        continue
                    }
                    if let baseline = continuedBaseline[id], userMessages(id) <= baseline { continue }
                    let snapshot = workspace.snapshot(of: session)
                    guard snapshot.state.isTerminal else { continue }
                    continuedBaseline[id] = nil
                    let event: AgentWorkflowEngine.Event
                    switch snapshot.state {
                    case .completed:
                        event = outcome(session, step: index, task: number)
                    case .cancelled:
                        event = .sessionFailed(step: index, task: number, error: "The session was stopped.")
                    default:
                        event = .sessionFailed(step: index, task: number, error: snapshot.summary ?? "The session failed.")
                    }
                    mutate(run.id) { AgentWorkflowEngine.apply(event, to: &$0) }
                }
            }
        }
    }

    /// What a finished session gives its task: its typed result, or its last message.
    private func outcome(_ session: WorkspaceRun, step: Int, task: Int) -> AgentWorkflowEngine.Event {
        guard let workspace else { return .sessionFailed(step: step, task: task, error: "Nook is not ready.") }
        let reply = workspace.lastAssistantText(session.id)
        guard var contract = session.outputContract else { return .taskDone(step: step, task: task, result: reply) }
        if !contract.isSettled { _ = contract.evaluate(reply: reply) }
        if let result = contract.result { return .taskDone(step: step, task: task, result: result) }
        return .sessionFailed(step: step, task: task, error: "The result does not match the step's output_schema: " + (contract.error ?? "no JSON value"))
    }

    private func checkShell(_ run: AgentWorkflowRun, step index: Int) {
        let step = run.steps[index]
        guard let statusFile = step.statusFile else { return }
        let key = "\(run.id)-\(index)"
        if let code = AgentWorkflowShell.exitCode(FileManager.default.contents(atPath: statusFile)) {
            shellOpen[key] = nil
            mutate(run.id) { AgentWorkflowEngine.apply(.shellEnded(step: index, exitCode: code, output: Self.output(step)), to: &$0) }
        } else if let open = shellOpen[key], !open() {
            // The terminal closed before the command reported (you closed it): it did not finish.
            shellOpen[key] = nil
            mutate(run.id) { AgentWorkflowEngine.apply(.shellInterrupted(step: index), to: &$0) }
        }
    }

    private static func output(_ step: AgentWorkflowStepState) -> String {
        guard let file = step.outputFile, let data = FileManager.default.contents(atPath: file) else { return "" }
        return String(decoding: data.suffix(64_000), as: UTF8.self)
    }

    private func userMessages(_ id: UUID) -> Int {
        workspace?.timeline(id).filter { $0.kind == .user }.count ?? 0
    }
}
