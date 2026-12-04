import XCTest

/// Workflows: reading one, the state machine (linear steps, questions, a fan-out with its concurrency limit and its
/// join), and keeping a run on disk so it goes on after a restart.
final class AgentWorkflowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func workflow(_ json: String, origin: AgentWorkflow.Origin = .agent) throws -> AgentWorkflow {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        switch AgentWorkflowParser.parse(object, origin: origin) {
        case .success(let workflow): return workflow
        case .failure(let error): XCTFail(error.message); throw error
        }
    }

    private func problem(_ json: String) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        if case .failure(let error) = AgentWorkflowParser.parse(object, origin: .agent) { return error.message }
        return nil
    }

    private func run(_ workflow: AgentWorkflow, input: String = "the login bug") -> AgentWorkflowRun {
        AgentWorkflowRun(workflow: workflow, input: input, folder: "/tmp/p", provider: "claude", permission: "acceptEdits", now: now)
    }

    private let shipIt = """
    {"name": "Ship it", "steps": [
      {"id": "plan", "prompt": "Plan a fix for {{input}}"},
      {"id": "go", "ask": "Build it?", "options": ["Yes", "No"], "stop_on": ["No"]},
      {"id": "build", "prompt": "Build: {{steps.plan.result}}", "worktree": true},
      {"id": "test", "shell": "swift test"},
      {"id": "review", "fan_out": ["security", "speed", "style"], "prompt": "Review {{item}} of {{steps.build}}", "concurrency": 2},
      {"id": "sum", "join": "Combine: {{results}}"}
    ]}
    """

    // MARK: Reading

    func testReadsEveryKindOfStep() throws {
        let flow = try workflow(shipIt)
        XCTAssertEqual(flow.name, "Ship it")
        XCTAssertEqual(flow.steps.map(\.kind), [.agent, .question, .agent, .shell, .fanOut, .join])
        XCTAssertEqual(flow.steps[1].options, ["Yes", "No"])
        XCTAssertEqual(flow.steps[1].stopOn, ["No"])
        XCTAssertTrue(flow.steps[2].worktree)
        XCTAssertEqual(flow.steps[4].items.count, 3)
        XCTAssertEqual(flow.steps[4].concurrency, 2)
        XCTAssertEqual(flow.origin, .agent)
    }

    func testRefusesWhatCannotRun() {
        XCTAssertNotNil(problem(#"{"steps": []}"#))
        XCTAssertNotNil(problem(#"{"steps": [{"title": "nothing"}]}"#))
        XCTAssertNotNil(problem(#"{"steps": [{"id": "a", "prompt": "x"}, {"id": "a", "prompt": "y"}]}"#), "duplicate id")
        XCTAssertNotNil(problem(#"{"steps": [{"join": "combine"}]}"#), "a join without a fan-out")
        XCTAssertNotNil(problem(#"{"steps": [{"fan_out": ["a"], "concurrency": 9}]}"#))
        XCTAssertNotNil(problem(#"{"steps": [{"prompt": "x", "session": "later"}, {"id": "later", "prompt": "y"}]}"#))
        XCTAssertNotNil(problem(#"{"steps": [{"ask": "Sure?", "options": ["Yes"]}]}"#), "one option is no choice")
        XCTAssertNotNil(problem(#"{"steps": [{"prompt": "x", "output_schema": "[1]"}]}"#))
        let many = (0...AgentWorkflowLimits.maxSteps).map { _ in #"{"prompt": "x"}"# }.joined(separator: ",")
        XCTAssertNotNil(problem(#"{"steps": [\#(many)]}"#))
        XCTAssertNil(problem(shipIt))
    }

    func testAWorkflowReadsBackFromItsJSON() throws {
        let flow = try workflow(shipIt)
        let again = try workflow(AgentWorkflowParser.text(flow))
        XCTAssertEqual(again.steps, flow.steps)
        XCTAssertEqual(again.name, flow.name)
    }

    func testAProjectsWorkflowsKeepTheirIDs() {
        let data = Data(#"{"scripts": [], "workflows": [{"name": "Check", "steps": [{"shell": "make check"}]}, {"name": "Bad", "steps": []}]}"#.utf8)
        let first = AgentWorkflowParser.project(data)
        XCTAssertEqual(first.map(\.name), ["Check"], "the one that does not read is left out")
        XCTAssertEqual(first.first?.origin, .project)
        XCTAssertEqual(AgentWorkflowParser.project(data).first?.id, first.first?.id)
        XCTAssertNotEqual(AgentWorkflowParser.stableID("Check"), AgentWorkflowParser.stableID("Check2"))
    }

    // MARK: The state machine

    func testLinearStepsQuestionsAndAFanOutWithItsJoin() throws {
        var run = run(try workflow(shipIt))
        var actions = AgentWorkflowEngine.advance(&run, now: now)
        XCTAssertEqual(actions, [.startSession(step: 0, task: 0, prompt: "Plan a fix for the login bug")])
        XCTAssertEqual(run.currentStep, 0)

        let plan = UUID()
        XCTAssertEqual(AgentWorkflowEngine.apply(.sessionStarted(step: 0, task: 0, session: plan), to: &run, now: now), [])
        actions = AgentWorkflowEngine.apply(.taskDone(step: 0, task: 0, result: "Patch Auth.swift"), to: &run, now: now)
        XCTAssertEqual(actions, [.ask(step: 1)])
        XCTAssertEqual(run.status, .waiting)
        XCTAssertEqual(run.waitingQuestions, [1])

        actions = AgentWorkflowEngine.apply(.answered(step: 1, answer: "yes"), to: &run, now: now)
        XCTAssertEqual(run.status, .running)
        XCTAssertEqual(actions, [.startSession(step: 2, task: 0, prompt: "Build: Patch Auth.swift")], "an earlier result fills the prompt")

        _ = AgentWorkflowEngine.apply(.sessionStarted(step: 2, task: 0, session: UUID()), to: &run, now: now)
        actions = AgentWorkflowEngine.apply(.taskDone(step: 2, task: 0, result: "Built on branch fix"), to: &run, now: now)
        XCTAssertEqual(actions, [.runShell(step: 3, command: "swift test")])

        actions = AgentWorkflowEngine.apply(.shellEnded(step: 3, exitCode: 0, output: "All tests passed"), to: &run, now: now)
        XCTAssertEqual(actions, [
            .startSession(step: 4, task: 0, prompt: "Review security of Built on branch fix"),
            .startSession(step: 4, task: 1, prompt: "Review speed of Built on branch fix")
        ], "the pool holds two sessions at a time")
        XCTAssertEqual(run.steps[4].tasks.map(\.status), [.starting, .starting, .pending])

        _ = AgentWorkflowEngine.apply(.sessionStarted(step: 4, task: 0, session: UUID()), to: &run, now: now)
        _ = AgentWorkflowEngine.apply(.sessionStarted(step: 4, task: 1, session: UUID()), to: &run, now: now)
        actions = AgentWorkflowEngine.apply(.taskDone(step: 4, task: 1, result: "fast enough"), to: &run, now: now)
        XCTAssertEqual(actions, [.startSession(step: 4, task: 2, prompt: "Review style of Built on branch fix")],
                       "a free place in the pool starts the next item")
        _ = AgentWorkflowEngine.apply(.taskDone(step: 4, task: 0, result: "no issues"), to: &run, now: now)
        actions = AgentWorkflowEngine.apply(.taskDone(step: 4, task: 2, result: "tidy"), to: &run, now: now)
        guard case .startSession(5, 0, let combine)? = actions.first else { return XCTFail("\(actions)") }
        XCTAssertTrue(combine.contains("## security\n\nno issues"))
        XCTAssertTrue(combine.contains("## style\n\ntidy"))

        actions = AgentWorkflowEngine.apply(.taskDone(step: 5, task: 0, result: "Ship it."), to: &run, now: now)
        XCTAssertEqual(actions, [.finished])
        XCTAssertEqual(run.status, .completed)
        XCTAssertNil(run.currentStep)
        XCTAssertEqual(run.finishedSteps, 6)
        XCTAssertEqual(run.steps[5].result, "Ship it.")
    }

    func testTheFanOutNeverRunsMoreThanItsLimit() throws {
        let items = (1...AgentWorkflowLimits.maxItems).map { "\"i\($0)\"" }.joined(separator: ",")
        var run = run(try workflow(#"{"steps": [{"fan_out": [\#(items)], "concurrency": 3}]}"#))
        var started = AgentWorkflowEngine.advance(&run, now: now).count
        var finished = 0
        while run.status.isActive {
            let active = run.steps[0].tasks.filter { $0.status == .starting || $0.status == .running }
            XCTAssertLessThanOrEqual(active.count, 3)
            guard let next = run.steps[0].tasks.firstIndex(where: { $0.status == .starting }) else { return XCTFail("stuck") }
            let actions = AgentWorkflowEngine.apply(.taskDone(step: 0, task: next, result: "{\"n\": \(next)}"), to: &run, now: now)
            started += actions.filter { if case .startSession = $0 { return true } else { return false } }.count
            finished += 1
        }
        XCTAssertEqual(started, AgentWorkflowLimits.maxItems)
        XCTAssertEqual(finished, AgentWorkflowLimits.maxItems)
        XCTAssertEqual(run.status, .completed)
        let results = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data((run.steps[0].result ?? "").utf8)) as? [[String: Int]])
        XCTAssertEqual(results.count, AgentWorkflowLimits.maxItems, "typed results come back as one JSON array")
        XCTAssertEqual(AgentWorkflowEngine.concurrency(AgentWorkflowStep(id: "x", kind: .fanOut)), AgentWorkflowLimits.defaultConcurrency)
    }

    func testAGateAnswerEndsTheWorkflow() throws {
        var run = run(try workflow(shipIt))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        _ = AgentWorkflowEngine.apply(.taskDone(step: 0, task: 0, result: "plan"), to: &run, now: now)
        let actions = AgentWorkflowEngine.apply(.answered(step: 1, answer: "No"), to: &run, now: now)
        XCTAssertEqual(actions, [.finished])
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.steps.map(\.status), [.done, .done, .skipped, .skipped, .skipped, .skipped])
        XCTAssertEqual(AgentWorkflowEngine.apply(.answered(step: 1, answer: "Yes"), to: &run, now: now), [], "an ended run takes nothing in")
    }

    func testAFailedStepFailsTheRun() throws {
        var run = run(try workflow(#"{"steps": [{"shell": "make"}, {"prompt": "after"}]}"#))
        XCTAssertEqual(AgentWorkflowEngine.advance(&run, now: now), [.runShell(step: 0, command: "make")])
        let actions = AgentWorkflowEngine.apply(.shellEnded(step: 0, exitCode: 2, output: "error: x"), to: &run, now: now)
        XCTAssertEqual(actions, [.finished])
        XCTAssertEqual(run.status, .failed)
        XCTAssertTrue(run.error?.contains("exit code 2") ?? false)
        XCTAssertEqual(run.steps[1].status, .skipped)
        XCTAssertEqual(run.steps[0].result, "error: x")
    }

    func testShellCommandsAreNeverFilledIn() throws {
        var run = run(try workflow(#"{"steps": [{"prompt": "x"}, {"shell": "echo {{steps.step1.result}}"}]}"#))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        let actions = AgentWorkflowEngine.apply(.taskDone(step: 0, task: 0, result: "$(rm -rf ~)"), to: &run, now: now)
        XCTAssertEqual(actions, [.runShell(step: 1, command: "echo {{steps.step1.result}}")])
    }

    func testStepsThatDoNotWaitAreJoinedByAWaitStep() throws {
        var run = run(try workflow(#"{"steps": [{"id": "a", "prompt": "A", "no_wait": true}, {"id": "b", "prompt": "B", "no_wait": true}, {"wait": []}, {"prompt": "C {{steps.step3.result}}"}]}"#))
        XCTAssertEqual(AgentWorkflowEngine.advance(&run, now: now), [
            .startSession(step: 0, task: 0, prompt: "A"), .startSession(step: 1, task: 0, prompt: "B")
        ])
        XCTAssertEqual(AgentWorkflowEngine.waitTargets(run.workflow, step: 2), [0, 1])
        XCTAssertEqual(AgentWorkflowEngine.apply(.taskDone(step: 1, task: 0, result: "b"), to: &run, now: now), [])
        let actions = AgentWorkflowEngine.apply(.taskDone(step: 0, task: 0, result: "a"), to: &run, now: now)
        XCTAssertEqual(actions, [.startSession(step: 3, task: 0, prompt: "C a\n\nb")])
    }

    func testATypedStepAsksForItsSchema() throws {
        var run = run(try workflow(#"{"steps": [{"prompt": "Rate it", "output_schema": {"type": "object", "required": ["score"]}}]}"#))
        guard case .startSession(_, _, let prompt)? = AgentWorkflowEngine.advance(&run, now: now).first else { return XCTFail() }
        XCTAssertTrue(prompt.hasPrefix("Rate it\n\n"))
        XCTAssertTrue(prompt.contains(#"{"required":["score"],"type":"object"}"#))
    }

    func testCancelSkipsWhatIsLeft() throws {
        var run = run(try workflow(shipIt))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        XCTAssertEqual(AgentWorkflowEngine.apply(.cancel, to: &run, now: now), [.finished])
        XCTAssertEqual(run.status, .cancelled)
        XCTAssertTrue(run.steps.allSatisfy { $0.status == .skipped })
    }

    // MARK: Persisting and resuming

    func testARunSurvivesARestartAndGoesOn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-runs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentWorkflowRunStore(directory: directory)

        var run = run(try workflow(shipIt))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        let plan = UUID()
        _ = AgentWorkflowEngine.apply(.sessionStarted(step: 0, task: 0, session: plan), to: &run, now: now)
        _ = AgentWorkflowEngine.apply(.taskDone(step: 0, task: 0, result: "the plan"), to: &run, now: now)
        store.save(run)

        // Nook quits here and starts again.
        var loaded = try XCTUnwrap(store.loadAll(now: now).first)
        XCTAssertEqual(loaded, run)
        XCTAssertEqual(AgentWorkflowEngine.resume(&loaded, now: now), [.ask(step: 1)], "the question shows again")
        let actions = AgentWorkflowEngine.apply(.answered(step: 1, answer: "Yes"), to: &loaded, now: now)
        XCTAssertEqual(actions, [.startSession(step: 2, task: 0, prompt: "Build: the plan")])
        XCTAssertEqual(loaded.sessionIDs, [plan])
    }

    func testAResumeStartsWhatHadNoSessionYet() throws {
        var run = run(try workflow(#"{"steps": [{"fan_out": ["a", "b", "c"], "concurrency": 2}]}"#))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        _ = AgentWorkflowEngine.apply(.sessionStarted(step: 0, task: 0, session: UUID()), to: &run, now: now)
        // Item b was asked to start, but Nook quit before its session existed.
        let actions = AgentWorkflowEngine.resume(&run, now: now)
        XCTAssertEqual(actions, [.startSession(step: 0, task: 1, prompt: "b")])
        XCTAssertEqual(run.steps[0].tasks.map(\.status), [.running, .starting, .pending])

        var single = self.run(try workflow(#"{"steps": [{"prompt": "x"}]}"#))
        _ = AgentWorkflowEngine.advance(&single, now: now)
        XCTAssertEqual(AgentWorkflowEngine.resume(&single, now: now), [.startSession(step: 0, task: 0, prompt: "x")])
    }

    func testACommandCutOffByARestartFails() throws {
        var run = run(try workflow(#"{"steps": [{"shell": "make"}]}"#))
        _ = AgentWorkflowEngine.advance(&run, now: now)
        XCTAssertEqual(AgentWorkflowEngine.apply(.shellInterrupted(step: 0), to: &run, now: now), [.finished])
        XCTAssertEqual(run.status, .failed)
    }

    func testTheStoreDropsOldFinishedRuns() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-runs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentWorkflowRunStore(directory: directory)
        let flow = try workflow(#"{"steps": [{"prompt": "x"}]}"#)
        var old = AgentWorkflowRun(workflow: flow, input: "", folder: "/", provider: "codex", permission: "ask", now: now)
        old.status = .completed
        var active = AgentWorkflowRun(workflow: flow, input: "", folder: "/", provider: "codex", permission: "ask", now: now)
        active.status = .running
        store.save(old)
        store.save(active)
        let later = now.addingTimeInterval(AgentWorkflowRunStore.keepFinished + 60)
        XCTAssertEqual(store.loadAll(now: later).map(\.id), [active.id], "an active run is always kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file(old.id).path))
    }

    func testAScheduledTaskCanStartAWorkflow() throws {
        let target = ScheduledTaskTarget.workflow(name: "Ship it", projectPath: "/p")
        let decoded = try JSONDecoder().decode(ScheduledTaskTarget.self, from: JSONEncoder().encode(target))
        XCTAssertEqual(decoded, target)
        XCTAssertEqual(decoded.workflowName, "Ship it")
        XCTAssertFalse(decoded.isNook)
        XCTAssertNil(decoded.sessionID)
    }

    func testTheLibraryKeepsYourWorkflows() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("workflows-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let library = AgentWorkflowLibrary(fileURL: file)
        XCTAssertEqual(library.load(), [])
        let flow = try workflow(shipIt, origin: .user)
        library.save([flow])
        XCTAssertEqual(library.load(), [flow])
    }

    func testTheShellCommandReportsItsExitCodeAndOutput() {
        let command = AgentWorkflowShell.command("make test", statusFile: "/tmp/s file", outputFile: "/tmp/o")
        XCTAssertTrue(command.hasPrefix("/bin/sh -c "))
        XCTAssertTrue(command.contains("make test"))
        XCTAssertTrue(command.contains("tee"))
        XCTAssertEqual(AgentWorkflowShell.exitCode(Data("0".utf8)), 0)
        XCTAssertEqual(AgentWorkflowShell.exitCode(Data(" 3\n".utf8)), 3)
        XCTAssertNil(AgentWorkflowShell.exitCode(nil))
    }

    #if os(macOS)
    func testTheShellCommandRunsForReal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let status = directory.appendingPathComponent("status").path
        let output = directory.appendingPathComponent("out").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AgentWorkflowShell.command("echo hello; exit 3", statusFile: status, outputFile: output)]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 3)
        XCTAssertEqual(AgentWorkflowShell.exitCode(FileManager.default.contents(atPath: status)), 3)
        XCTAssertEqual(try String(contentsOfFile: output, encoding: .utf8), "hello\n")
    }
    #endif
}
