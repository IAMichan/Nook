import Foundation

/// Codex sessions over `codex app-server`: one process per session that stays alive between
/// turns. A turn is `turn/start` on the session's thread; while it runs you can steer it (`turn/steer`), stop it
/// (`turn/interrupt`), and answer Codex's approval requests and questions here. When this Codex has no usable app-server
/// (too old), the session falls back to `codex exec` for good, and nothing is lost.
extension WorkspaceManager {
    /// Closes an idle Codex session after this long; the next message resumes the thread in a new process.
    private static let codexIdleSeconds: UInt64 = 10 * 60

    // MARK: Turns

    func launchCodexServerTurn(_ id: UUID, prompt: String, executable: String, showPrompt: Bool) {
        guard var run = run(id) else { return }
        codexIdleClose[id]?.cancel()
        codexIdleClose[id] = nil
        if showPrompt { append(id, RunEvent(kind: .user, text: shownPrompt(id, prompt))) }
        turns[id] = TurnState()
        if run.status == .completed || run.status == .failed || run.status == .stopped { run.move(to: .preparing) }
        run.move(to: .running)
        run.turnStartedAt = turnStart(id)
        replace(run)
        recap?.prompt(session: "run-" + id.uuidString, project: run.projectName, agent: run.provider.displayName)

        // Main thread switched since its thread opened: its config changes, so the thread is resumed in a new process.
        if let client = codexServers[id], client.isRunning, (client.ownSubagentsOff ?? false) != locksOwnSubagents(run) {
            closeCodexServer(id)
        }
        if let client = codexServers[id], client.isRunning {
            // Warmed up already: the turn starts at once, or as soon as the thread is open.
            if client.threadID != nil { startCodexTurn(id, client, prompt: prompt) } else { warmPrompts[id] = prompt }
            return
        }
        connectCodexServer(id, executable: executable, prompt: prompt)
    }

    /// Starts Codex's app-server for a session and opens its thread. With a prompt the turn follows right away; without
    /// one (warming up when you open the session, so your first message goes out at once) it waits for your message.
    func connectCodexServer(_ id: UUID, executable: String, prompt: String?) {
        guard let run = run(id) else { return }
        var environment = accountEnvironment(run.profileID)
        environment["NOOK_RUN_ID"] = id.uuidString
        environment.merge(SudoAskpass.launchEnvironment()) { _, new in new }
        let spec = placed(LaunchSpec(executable: executable, arguments: ["app-server"], extraEnvironment: environment,
                                     workingDirectory: run.workingDirectory, initialInput: [], keepsInputOpen: true), for: run)
        let client = CodexAppServerClient(spec: spec)
        client.ownSubagentsOff = locksOwnSubagents(run)
        client.onMessage = { [weak self] message, events in
            let start = client.process.batchStart
            let end = client.process.consumed
            Task { @MainActor in
                client.process.beginHandling(from: start)
                self?.handleCodexServer(id, client, message, events)
                client.process.markHandled(end)
            }
        }
        client.onExit = { [weak self] status, stderr in
            Task { @MainActor in
                guard let self else { return }
                self.codexServerExited(id, client, status: status, stderr: stderr, prompt: prompt ?? self.warmPrompts[id] ?? "", executable: executable)
            }
        }
        do {
            try client.start()
        } catch {
            if prompt != nil { failCodexTurn(id, tr("ws.error.launch", error.localizedDescription)) }
            return
        }
        codexServers[id] = client
        if prompt != nil { append(id, RunEvent(kind: .system, text: spec.displayCommand, tool: "launch")) }

        let instructions = AgentCredits.launchInstructions(launchInstructions(run), bridgeNote: bridge(for: id)?.note)
        let thread = CodexRPC.threadParams(cwd: run.workingDirectory, model: run.model,
                                           mcpServers: codexThreadServers(id, run),
                                           resumeID: run.providerSessionID, instructions: instructions.isEmpty ? nil : instructions,
                                           ownSubagentsOff: locksOwnSubagents(run),
                                           skillsOff: run.sessionMCP?.skillsOff ?? [])
        let method = run.providerSessionID == nil ? "thread/start" : "thread/resume"
        client.request("initialize", CodexRPC.initializeParams(), timeout: RPCDeadline.initialize) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.codexServerFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                    return
                }
                client.notify("initialized")
                client.request(method, thread, timeout: RPCDeadline.openSession) { [weak self] result in
                    Task { @MainActor in
                        guard let self else { return }
                        switch result {
                        case .failure(let error):
                            // The thread to resume is gone (cleared, or from another machine): say so and start a new one.
                            if method == "thread/resume", AgentErrorText.sessionGone(error.localizedDescription),
                               self.codexServers[id] === client {
                                self.codexServers[id] = nil
                                client.stop()
                                self.append(id, RunEvent(kind: .system, text: tr("ws.acp.noLoad", run.provider.displayName)))
                                self.update(id) { $0.providerSessionID = nil }
                                // The new thread starts from what happened so far.
                                let waiting = prompt ?? self.warmPrompts.removeValue(forKey: id)
                                return self.connectCodexServer(id, executable: executable,
                                                               prompt: self.carryOverConversation(id, prompt: waiting))
                            }
                            self.codexServerFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                        case .success(let response):
                            let threadID = (response.dictionary["thread"] as? [String: Any])?["id"] as? String ?? run.providerSessionID
                            client.threadID = threadID
                            self.update(id) {
                                if let threadID { $0.providerSessionID = threadID }
                                if let model = response.dictionary["model"] as? String, !model.isEmpty { $0.resolvedModel = model }
                            }
                            if let threadID { self.noteConversationSession(id, threadID, keepsHistory: false) }
                            self.checkCodexConnectors(id, client)
                            self.runWaitingGoalCommand(id, client)
                            if let next = prompt ?? self.warmPrompts.removeValue(forKey: id) {
                                self.startCodexTurn(id, client, prompt: next)
                            } else {
                                self.scheduleCodexIdleClose(id)
                            }
                        }
                    }
                }
            }
        }
    }

    private func startCodexTurn(_ id: UUID, _ client: CodexAppServerClient, prompt: String) {
        guard let run = run(id), let thread = client.threadID else { return }
        let planModel = run.model.isEmpty ? run.resolvedModel : run.model
        var text = prompt
        // A goal as the very first message comes here without passing `send`.
        if codexGoalStarting[id] == nil, case .set(let objective)? = SessionGoals.command(in: prompt) {
            codexGoalStarting[id] = .set(objective)
            text = SessionGoals.firstTurn(objective: objective)
        }
        // Without a model name Codex's own plan mode is unavailable: the read-only sandbox and this line keep it to a plan.
        if run.mode == .plan, (planModel ?? "").isEmpty { text = "Create a plan only; do not make any changes.\n\n" + prompt }
        turns[id]?.codexBaseline = codexTotals[id]
        var params = CodexRPC.turnStartParams(threadID: thread, text: text, cwd: run.workingDirectory, model: run.model,
                                              mode: run.mode, permission: run.permission, planModel: planModel,
                                              effort: run.effort,
                                              additionalDirectories: run.isRemote ? [] : SessionProjects.existing(run.attachedProjects))
        params.merge(SpeedTiers.codexTurnParam(tier: run.speedTier, offered: speedTiers(for: run))) { $1 }
        // A typed result the session still owes: Codex holds this turn's final message to the schema.
        params.merge(run.provider.capabilities.structuredOutput.turnParameters(schema: owedSchema(run))) { $1 }
        // What MCP apps told the agent: text an MCP server wrote, so it goes in as untrusted context.
        let appContexts = takeMcpAppContexts(id)
        if !appContexts.isEmpty {
            params["additionalContext"] = Dictionary(uniqueKeysWithValues: appContexts.map { ($0.key, ["kind": "untrusted", "value": $0.text]) })
        }
        // `/review`: Codex's own review of the changes (`review/start`), as a turn on this thread; its findings come back
        // as the turn's answer (an `agentMessage`).
        let review = SessionCommands.codexReviewTarget(prompt)
        let method = review == nil ? "turn/start" : "review/start"
        // Going back to before a message dropped later turns: Codex forgets them before this turn starts.
        let startParams: [String: Any] = review.map { ["threadId": thread, "target": $0] } ?? params
        applyCodexRollback(id, client, thread: thread) { [weak self] failure in
            guard let self else { return }
            if let failure {
                self.failCodexTurn(id, tr("ws.revert.conversationFailed", failure))
                return
            }
            self.prepareCodexGoal(id, client, thread: thread) { [weak self] failure in
                guard let self else { return }
                if let failure {
                    self.failCodexTurn(id, failure)
                    return
                }
                client.request(method, startParams, timeout: RPCDeadline.startTurn) { [weak self] result in
                    Task { @MainActor in
                        guard let self else { return }
                        switch result {
                        case .failure(let error) where error.isTimeout:
                            // A server that hangs on starting a turn is not used again: the next message starts a new one.
                            self.codexServerFailed(id, client, error, prompt: prompt, executable: client.process.spec.executable)
                        case .failure(let error):
                            self.failCodexTurn(id, error.localizedDescription)
                        case .success(let response):
                            if let turn = (response.dictionary["turn"] as? [String: Any])?["id"] as? String {
                                client.turnID = turn
                                self.noteConversationTurn(id, turnID: turn)
                            }
                            self.activateCodexGoal(id, client, thread: thread)
                        }
                    }
                }
            }
        }
    }

    /// Steers the running turn with a new message: `turn/steer` for Codex, a `priority: "now"` message for Claude Code, and
    /// for an agent without native steering an interrupt followed by the message as the next prompt (see `SteerRoute`).
    /// While the agent changes a file it waits, shown as not taken in yet, and goes in once the change is done
    /// (`holdSteer`). False when the session cannot be steered right now.
    @discardableResult
    func steer(_ id: UUID, text: String, promoted: Bool = false) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, canSteer(id) else { return false }
        // Codex takes a goal outside its turns: it waits for this turn to end, as a turn of its own.
        if takesGoalOutsideTurns(id), SessionGoals.command(in: clean) != nil {
            enqueue(id, text: clean)
            return true
        }
        let mark: RunEvent.SteerKind = promoted ? .promoted : .steer
        if turns[id]?.timeline.isEditing == true || heldSteers[id] != nil {
            holdSteer(id, text: clean, mark: mark)
            return true
        }
        return deliverSteer(id, [HeldSteer(text: clean, mark: mark)], shown: false)
    }

    /// Takes steers into the running turn. `shown`: their bubbles are in the timeline already (held steers), so none is
    /// added; one the agent does not say it read is marked taken in now.
    @discardableResult
    func deliverSteer(_ id: UUID, _ steers: [HeldSteer], shown: Bool) -> Bool {
        guard let first = steers.first else { return false }
        func show(_ steer: HeldSteer) {
            if !shown {
                append(id, steerEvent(id, text: steer.text, mark: steer.mark))
            } else if run(id)?.provider.capabilities.echoesSteers != true, let bubble = steer.eventID {
                mutateEvent(id, bubble) { $0.steerStatus = nil }
            }
        }
        if steerRoute(id) == .interruptRestart {
            // One interrupt for all of them: they go out together as the next prompt, which shows its bubble then
            // (or, for held steers, takes theirs).
            if shown { pendingSendNowShown[id] = steers.compactMap(\.eventID) }
            return steerByRestart(id, text: steers.map(\.text).joined(separator: "\n\n"), mark: first.mark)
        }
        if let process = processes[id], let channel = run(id)?.provider.capabilities.processChannel {
            switch channel {
            case .claudeStreamJSON:
                for steer in steers {
                    show(steer)
                    turns[id]?.steered = true
                    process.send(ClaudeStreamParser.userMessage(withExtraProjectsNote(id, steer.text), steer: true))
                }
                return true
            case .piRPC:
                for steer in steers {
                    show(steer)
                    process.send(PiRPC.prompt(withExtraProjectsNote(id, steer.text), steer: true))
                }
                return true
            case .none:
                break
            }
        }
        guard let client = codexServers[id], let thread = client.threadID, let turn = client.turnID else { return false }
        for steer in steers {
            show(steer)
            client.request("turn/steer", CodexRPC.steerParams(threadID: thread, turnID: turn, text: withExtraProjectsNote(id, steer.text))) { [weak self] result in
                guard case .failure(let error) = result else { return }
                Task { @MainActor in self?.append(id, RunEvent(kind: .error, text: tr("ws.steer.failed", error.localizedDescription))) }
            }
        }
        return true
    }

    /// A message of yours marked as taken into a running turn.
    func steered(_ event: RunEvent, _ mark: RunEvent.SteerKind) -> RunEvent {
        var event = event
        event.steer = mark
        return event
    }

    /// A running turn that can take a new message right away: Codex on app-server, Claude Code on its live process (not while
    /// it waits for an answer to its question), or an agent that is steered by interrupting it; never once it is being stopped.
    func canSteer(_ id: UUID) -> Bool {
        steerRoute(id) != .unavailable
    }

    func steerRoute(_ id: UUID) -> SteerRoute {
        guard let run = run(id) else { return .unavailable }
        let nativeReady = run.provider.capabilities.processChannel != .none
            ? processes[id]?.isRunning == true && questions[id] == nil
            : codexServers[id]?.turnID != nil
        return SteerRoute.choose(run.provider.capabilities, nativeReady: nativeReady, active: run.status.isActive && turns[id] != nil,
                                 ending: turns[id]?.stopping == true || turns[id]?.finished == true,
                                 waitingOnYou: run.status == .waitingApproval || waitsOnQuestion(id))
    }

    /// Steering an agent that cannot take a message into its turn: the turn is interrupted and the message goes out as the
    /// next prompt as soon as the turn has ended (the same path as "send now" for a queued message, `sendPendingNow`).
    private func steerByRestart(_ id: UUID, text: String, mark: RunEvent.SteerKind) -> Bool {
        append(id, RunEvent(kind: .system, text: tr("ws.steer.restart")))
        pendingSendNow[id] = text
        pendingSendNowSteer[id] = mark
        stop(id)
        return true
    }

    /// Stops the running turn politely (`turn/interrupt`). False when this is not a Codex app-server session.
    func stopCodexServerTurn(_ id: UUID) -> Bool {
        guard let client = codexServers[id], run(id)?.status.isActive == true else { return false }
        // Pressing Stop again changes nothing: the first one is still on its way.
        if turns[id]?.stopping == true { return true }
        turns[id]?.stopping = true
        expireApprovals(id)
        questions[id] = nil
        append(id, RunEvent(kind: .system, text: tr("ws.event.stopping")))
        if let thread = client.threadID, let turn = client.turnID {
            client.request("turn/interrupt", CodexRPC.interruptParams(threadID: thread, turnID: turn)) { _ in }
        } else {
            // Still starting up: end the process; its exit marks the session stopped.
            client.stop()
        }
        return true
    }

    func closeCodexServer(_ id: UUID) {
        codexIdleClose[id]?.cancel()
        codexIdleClose[id] = nil
        codexServers.removeValue(forKey: id)?.stop()
        settleBackgroundCommands(id)
    }

    // MARK: Decisions

    /// Answers a Codex approval request. False when the request is not one of Codex's.
    func decideCodex(_ runID: UUID, requestID: String, _ decision: Decision) -> Bool {
        guard let request = codexRequests.removeValue(forKey: requestID) else { return false }
        if decision == .always, let run = run(runID) {
            // Codex's own "for this session" only covers the exact command: Nook remembers the kind for this mode.
            var granted = sessionApprovals[runID] ?? SessionApprovals()
            granted.grant(kind: approvalKind(request), mode: run.permission)
            sessionApprovals[runID] = granted
        }
        let pending = approvals[runID]?.first { $0.id == requestID }
        codexServers[runID]?.respond(request.rpcID, CodexRPC.decision(request, allow: decision != .deny, always: decision == .always))
        approvals[runID]?.removeAll { $0.id == requestID }
        recap?.decision(allowed: decision != .deny)
        if let pending { mutateEvent(runID, pending.eventID) { $0.state = decision == .deny ? .denied : .allowed } }
        if (approvals[runID]?.isEmpty ?? true), !waitsOnQuestion(runID) { update(runID) { $0.move(to: .running) } }
        onApprovalGone?(requestID)
        return true
    }

    /// Answers a question: per question id the chosen labels, or your own text.
    func answer(_ runID: UUID, questionID: String, answers: [String: [String]]) {
        guard let question = questions[runID]?.first(where: { $0.id == questionID }) else { return }
        // Nobody left to answer (the process ended): the answer goes as a message, as after a restart.
        let gone: Bool
        switch question.origin {
        case .claude, .pi: gone = processes[runID] == nil
        case .openCode: gone = openCodeLinks[runID] == nil
        case .codex, .message, .restored: gone = false
        }
        questions[runID]?.removeAll { $0.id == questionID }
        if questions[runID]?.isEmpty == true { questions[runID] = nil }
        let shown = RestartRequests.message(question.questions, answers: answers, restored: question.isRestored || gone)
        if gone {
            _ = deliver(runID, text: shown, mode: .auto)
            return
        }
        switch question.origin {
        case .codex(let rpcID):
            codexServers[runID]?.respond(rpcID, CodexRPC.answers(answers))
        case .claude(let requestID, let input):
            processes[runID]?.send(ClaudeStreamParser.questionAnswer(requestID: requestID, input: input, questions: question.questions,
                                                                     answers: answers))
        case .pi(let requestID):
            processes[runID]?.send(PiRPC.dialogResponse(requestID: requestID,
                                                        value: question.questions.first.flatMap { answers[$0.id]?.first }))
        case .openCode(let form):
            answerOpenCode(runID, form: form, answers: answers)
        case .message, .restored:
            // Into the turn when the agent takes it there, else as the next message: your bubble shows it either way.
            // A restored one resumes the conversation the way any message of yours does.
            _ = deliver(runID, text: shown, mode: .auto)
            return
        }
        append(runID, RunEvent(kind: .user, text: shown))
        if (approvals[runID]?.isEmpty ?? true), !waitsOnQuestion(runID) { update(runID) { $0.move(to: .running) } }
    }

    // MARK: Messages

    func handleCodexServer(_ id: UUID, _ client: CodexAppServerClient, _ message: CodexRPCMessage, _ events: [CodexStreamEvent]) {
        guard codexServers[id] === client else { return }
        for event in events {
            switch event {
            case .turnStarted(let turn):
                client.turnID = turn
                client.lastTurnID = turn
                noteConversationTurn(id, turnID: turn)
                // Codex started a turn on its own (background work it waited for finished): the session works again.
                if let run = run(id), !run.status.isActive, turns[id] == nil { wakeCodexServer(id) }
            case .approval(let request):
                presentCodexApproval(id, request)
            case .question(let rpcID, let items):
                let pending = PendingQuestion(id: "codexq-" + rpcID.text, runID: id, questions: items, origin: .codex(rpcID), created: Date())
                questions[id, default: []].append(pending)
                update(id) { $0.move(to: .waitingApproval) }
                asked(id, pending)
            case .asyncQuestion(let itemID, let items):
                // Codex goes on working: the question waits for you without holding the turn.
                let pending = PendingQuestion(id: "codexasync-" + itemID, runID: id, questions: items, origin: .message, created: Date())
                guard !(questions[id] ?? []).contains(where: { $0.id == pending.id }) else { continue }
                questions[id, default: []].append(pending)
                asked(id, pending)
            case .userMessage(let text, let thread):
                // Codex took a message of yours into the conversation: a steer it had not read yet is read now. A
                // subagent's thread has messages of its own.
                if thread == nil || thread == client.threadID { steerEchoed(id, text: text) }
            case .unsupportedRequest(let rpcID):
                client.respondError(rpcID, message: "Nook does not support this request.")
            case .rateLimits(let limits):
                codexLimitSnapshots[id] = limits
                if let run = run(id) { onCodexRateLimits?(limits, run.profileID) }
            case .mcpApp(let callID, let server, let tool, let arguments, let result, let uri):
                captureMcpApp(id, client, callID: callID, server: server, tool: tool, arguments: arguments, result: result, resourceUri: uri)
            case .commandFinished(_, let command, let output, let exitCode)
                where turns[id] == nil && run(id)?.status.isActive != true:
                // A command left running in the background finished after the turn: its result goes to Codex as a new
                // turn, so Codex can act on it.
                handleCodex(event, id: id)
                noteSubagentsWorking(id)
                append(id, RunEvent(kind: .system, text: tr("ws.wake.command", ToolSummary.oneLine(command, 80)), tool: "wake"))
                let message = BackgroundWork.codexMessage(command: command, exitCode: exitCode, output: output)
                // Codex carries on its own work: its working timer keeps going (`TurnTimer`).
                if let run = run(id), run.canContinue, processes[id] == nil, !run.status.isActive {
                    sendHidden(id, text: message, origin: .notice)
                } else {
                    enqueue(id, text: message, origin: .notice)
                }
            default:
                handleCodex(event, id: id)
            }
        }
    }

    private func approvalKind(_ request: CodexApprovalRequest) -> ApprovalKind {
        switch request.kind {
        case .command, .legacyCommand: return .command
        case .fileChange, .legacyPatch: return .fileChange
        // "Always" for an MCP tool covers that one tool of that server, not every integration.
        case .mcpTool: return .other("mcp:\(request.server)/\(request.tool.isEmpty ? request.reason : request.tool)")
        }
    }

    private func presentCodexApproval(_ id: UUID, _ request: CodexApprovalRequest) {
        // Codex keeps the turn's approval policy: rights you raised during the turn are applied here.
        if let run = run(id), LiveRights.coversCodex(request.kind, permission: run.permission, mode: run.mode) {
            codexServers[id]?.respond(request.rpcID, CodexRPC.decision(request, allow: true, always: false))
            return
        }
        // Allowed for this session before: answer without asking again (a dangerous command is never covered).
        if let run = run(id), sessionApprovals[id]?.isGranted(kind: approvalKind(request), mode: run.permission) == true,
           !(request.kind == .command || request.kind == .legacyCommand) || CommandRisk.assess(request.command).level != .danger {
            codexServers[id]?.respond(request.rpcID, CodexRPC.decision(request, allow: true, always: false))
            append(id, RunEvent(kind: .system, text: tr("ws.event.sessionAllowed", ToolSummary.oneLine(request.command.isEmpty ? request.reason : request.command, 80))))
            return
        }
        let requestID = PermissionRequestID.scoped("codex", session: id, native: request.rpcID.text)
        if request.kind == .mcpTool {
            presentCodexMcpApproval(id, request, requestID: requestID)
            return
        }
        let isCommand = request.kind == .command || request.kind == .legacyCommand
        let tool = isCommand ? "shell" : "apply_patch"
        var input: [String: Any] = [:]
        if isCommand { input["command"] = request.command }
        if !request.cwd.isEmpty { input[isCommand ? "cwd" : "path"] = request.cwd }
        if !request.reason.isEmpty { input["reason"] = request.reason }
        let summary = isCommand ? "shell · " + ToolSummary.oneLine(request.command, 120)
            : (request.reason.isEmpty ? tr("ws.codex.fileChange") : request.reason)
        let event = RunEvent(kind: .approval, text: summary, tool: tool, callID: requestID, detail: ToolSummary.json(input), state: .pending)
        append(id, event)
        // A non-empty suggestion list enables "Always", which Codex knows as "accept for this session".
        let pending = PendingPermission(id: requestID, runID: id, tool: tool, summary: summary, input: JSONBox(input),
                                        suggestions: JSONBox(["session"]), eventID: event.id, created: Date(),
                                        // Why a command asks (it wants the network, say); a file change's reason is its title.
                                        ask: PermissionAsk(reason: isCommand ? request.reason : ""))
        codexRequests[requestID] = request
        approvals[id, default: []].append(pending)
        update(id) { $0.move(to: .waitingApproval) }
        if let run = run(id) { onApproval?(run, pending) }
    }

    /// An MCP server's request through Codex (a tool that wants to run, or something to confirm). Nook remembers
    /// "Always" for this tool itself, so it is offered even when Codex cannot remember it.
    private func presentCodexMcpApproval(_ id: UUID, _ request: CodexApprovalRequest, requestID: String) {
        codexRequests[requestID] = request
        presentMcpRequest(id, requestID: requestID, server: request.server, tool: request.tool, message: request.reason,
                          arguments: request.arguments, suggestions: JSONBox(["session"]))
    }

    /// The events only app-server sends, routed here from `handleCodex`.
    func handleCodexServerEvent(_ event: CodexStreamEvent, id: UUID) {
        switch event {
        case .messageDelta(let item, let text):
            feed(id, .textDelta(text, item: item))
        case .messageCompleted(let item, let text):
            feed(id, .text(text, item: item))
        case .reasoningStarted:
            feed(id, .composing(.thinking))
        case .reasoningDelta(let item, let text):
            feed(id, .thinkingDelta(text, item: item))
        case .reasoningCompleted(let item, let text):
            feed(id, .thinking(text, item: item))
        case .commandOutput(let item, let delta):
            feed(id, .toolUpdated(id: item, output: delta, appending: true))
        case .tokenUsage(let usage):
            codexTotals[id] = usage.total
            turns[id]?.lastContext = usage.last.context + usage.last.output
            if let window = usage.contextWindow { turns[id]?.contextWindow = window }
        case .turnFinished(let status, let error, let duration):
            finishCodexTurn(id, status: status, error: error, duration: duration)
        case .plan(let text):
            pauseLive(id)
            append(id, RunEvent(kind: .assistant, text: text, tool: "plan", state: .done))
        case .tasks(let steps):
            setTasks(id, steps)
        case .goal(let update, let thread):
            if thread == nil || thread == codexServers[id]?.threadID { noteGoal(id, update) }
        case .subagentSpawned(let callID, let prompt, let model, let threads, let failed):
            // The same shape as Claude Code's Agent call, so the subagent bar shows Codex's subagents too.
            guard turns[id]?.timeline.eventID(forCall: callID) == nil else { return }
            let input: [String: Any] = ["description": TimelinePresentation.headline(prompt, limit: 80), "prompt": prompt,
                                        "subagent_type": model ?? "codex"]
            feed(id, .toolStarted(AgentToolCall(id: callID, name: CanonicalTool.subagentName, title: CanonicalTool.subagentName + " · " + TimelinePresentation.headline(prompt, limit: 80),
                                                detail: ToolSummary.json(input), input: JSONBox(input), state: failed ? .failed : .running)))
            guard let eventID = turns[id]?.timeline.eventID(forCall: callID) else { return }
            for thread in threads { codexSubagents[id, default: [:]][thread] = eventID }
        case .subagentStates(let states):
            for (thread, state) in states where state.isFinished {
                guard let eventID = codexSubagents[id]?[thread] else { continue }
                mutateEvent(id, eventID) { event in
                    event.state = state.isFailure ? .failed : .done
                    if let message = state.message, !message.isEmpty { event.output = RunEvent.clip(message) }
                }
                codexSubagents[id]?[thread] = nil
            }
        case .notice(let text):
            if text == "compact" { compactionFinished(id) } else { append(id, RunEvent(kind: .system, text: text)) }
        case .compaction(let phase):
            noteCompaction(id, phase)
        default:
            break
        }
    }

    private func finishCodexTurn(_ id: UUID, status: String, error: String?, duration: Double?) {
        pauseLive(id)
        let state = turns[id]
        // This turn's own tokens: the thread's total now minus the total when it started.
        var usage = TurnUsage()
        if let total = codexTotals[id] {
            let base = state?.codexBaseline ?? TokenCounts()
            usage.inputTokens = max(0, total.input - base.input)
            usage.outputTokens = max(0, total.output - base.output)
            usage.cacheReadTokens = max(0, total.cacheRead - base.cacheRead)
            usage.cacheWriteTokens = max(0, total.cacheWrite - base.cacheWrite)
        }
        usage.contextTokens = state?.lastContext
        usage.contextWindow = state?.contextWindow
        usage.durationSeconds = duration ?? state.map { Date().timeIntervalSince($0.started) }
        turns[id]?.finished = true
        codexServers[id]?.turnID = nil
        let stopped = (state?.stopping ?? false) || status == "interrupted"
        let failed = !stopped && status == "failed"
        update(id) { run in
            run.usage.add(usage)
            if stopped { run.move(to: .stopped) } else if failed { run.move(to: .failed, detail: error) } else { run.move(to: .completed) }
        }
        if failed {
            append(id, RunEvent(kind: .error, text: error ?? tr("ws.event.failed", status)))
            noteFailure(id, text: error)
        }
        if stopped { append(id, RunEvent(kind: .system, text: tr("ws.event.stopped"))) }
        append(id, RunEvent(kind: .result, text: resultLine(usage, denials: 0, for: id), state: failed ? .failed : .done))
        expireApprovals(id)
        questions[id] = nil
        turns[id] = nil
        turnDidFinish(id)
        scheduleGitRefresh(id, delay: 0.5)
        if !sendPendingNow(id) { sendQueued(id) }
        scheduleCodexIdleClose(id)
    }

    private func wakeCodexServer(_ id: UUID) {
        guard var run = run(id) else { return }
        codexIdleClose[id]?.cancel()
        codexIdleClose[id] = nil
        turns[id] = TurnState()
        append(id, RunEvent(kind: .system, text: tr("ws.wake.background"), tool: "wake"))
        if run.status == .completed || run.status == .failed || run.status == .stopped { run.move(to: .preparing) }
        run.move(to: .running)
        run.turnStartedAt = turnStart(id, continuing: true)
        replace(run)
    }

    private func scheduleCodexIdleClose(_ id: UUID) {
        codexIdleClose[id]?.cancel()
        let seconds = idleSeconds(id, Self.codexIdleSeconds)
        codexIdleClose[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.run(id)?.status.isActive != true else { return }
            self.closeCodexServer(id)
        }
    }

    // MARK: Failures

    /// The handshake or thread failed. A Codex without app-server support gets `codex exec` from now on.
    private func codexServerFailed(_ id: UUID, _ client: CodexAppServerClient, _ error: CodexAppServerError, prompt: String?, executable: String) {
        guard codexServers[id] === client else { return }
        codexServers[id] = nil
        client.stop()
        warmPrompts[id] = nil
        // Warming up failed with no message waiting: remember an old Codex, and the next message starts it again.
        guard let prompt else {
            if error.meansUnsupported { codexExecOnly.insert(executable) }
            return
        }
        if error.meansUnsupported {
            fallBackToExec(id, prompt: prompt, executable: executable)
        } else {
            failCodexTurn(id, WorkspaceManager.cleanError(error.localizedDescription, status: 1))
        }
    }

    private func fallBackToExec(_ id: UUID, prompt: String, executable: String) {
        codexExecOnly.insert(executable)
        turns[id] = nil
        append(id, RunEvent(kind: .system, text: tr("ws.codex.execFallback")))
        launchTurn(id, prompt: prompt, executable: executable, showPrompt: false)
    }

    func codexServerExited(_ id: UUID, _ client: CodexAppServerClient, status: Int32, stderr: String, prompt: String, executable: String) {
        guard codexServers[id] === client else { return }
        codexServers[id] = nil
        codexIdleClose[id]?.cancel()
        codexIdleClose[id] = nil
        warmPrompts[id] = nil
        settleBackgroundCommands(id)
        guard let state = turns[id], !state.finished else { return }
        if client.threadID == nil, CodexAppServerError.exited(stderr).meansUnsupported {
            fallBackToExec(id, prompt: prompt, executable: executable)
            return
        }
        pauseLive(id)
        expireApprovals(id)
        questions[id] = nil
        turns[id] = nil
        if state.stopping {
            update(id) { $0.move(to: .stopped) }
            append(id, RunEvent(kind: .system, text: tr("ws.event.stopped")))
        } else {
            let detail = WorkspaceManager.cleanError(state.lastError ?? stderr, status: status)
            update(id) { $0.move(to: .failed, detail: detail) }
            append(id, RunEvent(kind: .error, text: detail))
            turnDidFinish(id)
        }
        scheduleGitRefresh(id, delay: 0.2)
    }

    private func failCodexTurn(_ id: UUID, _ message: String) {
        codexGoalStarting[id] = nil
        pauseLive(id)
        turns[id] = nil
        update(id) { $0.move(to: .failed, detail: message) }
        append(id, RunEvent(kind: .error, text: message))
        turnDidFinish(id)
    }
}
