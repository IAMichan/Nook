import Foundation

/// Gemini CLI, OpenCode, Cursor and Grok over ACP: one agent process per session, kept alive
/// between turns. A turn is `session/prompt`; its reply ends the turn. Messages and thoughts stream in as
/// `session/update`, tool calls show live, and the agent's permission requests are answered here (or right away when the
/// session's rights allow it). A continued conversation is `session/load` when the agent supports it.
extension WorkspaceManager {
    private static let acpIdleSeconds: UInt64 = 10 * 60

    // MARK: Turns

    func launchAcpTurn(_ id: UUID, prompt: String, executable: String, showPrompt: Bool) {
        guard var run = run(id) else { return }
        acpIdleClose[id]?.cancel()
        acpIdleClose[id] = nil
        if showPrompt { append(id, RunEvent(kind: .user, text: shownPrompt(id, prompt))) }
        // Your message starts over: whatever the agent sent by itself since is not a turn any more.
        acpWakeBuffer[id] = nil
        turns[id] = TurnState()
        if run.status == .completed || run.status == .failed || run.status == .stopped { run.move(to: .preparing) }
        run.move(to: .running)
        run.turnStartedAt = turnStart(id)
        replace(run)
        recap?.prompt(session: "run-" + id.uuidString, project: run.projectName, agent: run.provider.displayName)

        if let client = acpClients[id], client.isRunning {
            // Warmed up already: the prompt goes at once, or as soon as the session is open.
            if client.sessionID != nil { sendAcpPrompt(id, client, prompt: prompt) } else { warmPrompts[id] = prompt }
            return
        }
        connectAcp(id, executable: executable, prompt: prompt)
    }

    /// Starts the agent's ACP server and opens (or loads) its session. With a prompt it is sent right away; without one
    /// (warming up when you open the session) the session waits for your first message.
    func connectAcp(_ id: UUID, executable: String, prompt: String?) {
        guard let run = run(id) else { return }
        var input = AgentCommand.Input(provider: run.provider, executable: executable, prompt: prompt ?? "", model: run.model, mode: run.mode,
                                       permission: run.permission, instructions: launchInstructions(run), workingDirectory: run.workingDirectory,
                                       resumeSessionID: run.providerSessionID, accountEnvironment: accountEnvironment(run.profileID), runID: id,
                                       additionalDirectories: run.isRemote ? [] : SessionProjects.existing(run.attachedProjects))
        // An ACP agent you added runs its own command line; without it (removed in Settings) there is nothing to start.
        if run.provider == .acp {
            guard let agent = CustomAgents.agent(for: run.profileID) else {
                if prompt != nil { failAcpTurn(id, tr("ws.acp.agentGone")) }
                return
            }
            input.customAgent = agent
        }
        var spec = AgentCommand.acpSpec(input)
        // "Only these servers" where the agent takes an allow list at launch (Gemini CLI).
        if input.customAgent == nil {
            spec.arguments += SessionMCP.exclusiveArguments(sessionMCPLaunch(run), provider: run.provider, bridge: bridge(for: id) != nil)
        }
        if run.provider == .antigravity {
            // Its own profile folder, harness and sign-in helper; your other Google settings stay out.
            guard let environment = prepareAntigravity(profileID: run.profileID, executable: executable) else {
                if prompt != nil { failAcpTurn(id, tr("ws.antigravity.notInstalled")) }
                return
            }
            spec.extraEnvironment.merge(environment) { $1 }
            spec.removedEnvironment = AntigravityAcp.removedEnvironment
        }
        spec = placed(spec, for: run)
        let client = AcpClient(spec: spec)
        client.onText = { [weak self] line in
            guard let url = AntigravityAcp.signInURL(inLine: line) else { return }
            Task { @MainActor in self?.openAntigravitySignIn(id, url) }
        }
        // A frame Nook cannot read is skipped, not the end of the session; the log says what it was.
        client.onBrokenFrame = { line in
            Log.agents.warning("ACP agent wrote a line Nook cannot read: \(String(line.prefix(200)), privacy: .private)")
        }
        client.onMessage = { [weak self] message, events in
            let start = client.process.batchStart
            let end = client.process.consumed
            Task { @MainActor in
                client.process.beginHandling(from: start)
                self?.handleAcp(id, client, message, events)
                client.process.markHandled(end)
            }
        }
        client.onExit = { [weak self] status, stderr in
            Task { @MainActor in
                guard let self else { return }
                self.acpExited(id, client, status: status, stderr: stderr, prompt: prompt ?? self.warmPrompts[id] ?? "", executable: executable)
            }
        }
        do {
            try client.start()
        } catch {
            if prompt != nil { failAcpTurn(id, tr("ws.error.launch", error.localizedDescription)) }
            return
        }
        acpClients[id] = client
        if prompt != nil { append(id, RunEvent(kind: .system, text: spec.displayCommand, tool: "launch")) }

        let bridge = self.bridge(for: id).map { launch in
            (command: launch.script, args: ["--agent", run.provider.rawValue], env: launch.environment(runID: id))
        }
        let provider = run.provider
        let profileID = run.profileID
        client.request("initialize", AcpRPC.initializeParams(), timeout: RPCDeadline.initialize) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    self.acpFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                case .success(let response):
                    client.sessionCapabilities = AcpSessionCapabilities(initialize: response.dictionary)
                    self.acpForks[Self.acpAgentKey(run)] = client.sessionCapabilities.fork
                    client.authMethods = AcpRPC.authMethodIDs(response.dictionary)
                    client.terminalSignIn = AcpRPC.authMethods(response.dictionary).first { $0.type == AcpAuthMethod.terminal }
                    self.learnModels(provider, AgentModelCatalog.acp(response.dictionary), profileID: profileID)
                    guard provider == .antigravity else {
                        return self.openAcpSession(id, client, bridge: bridge, prompt: prompt, executable: executable)
                    }
                    // Antigravity signs in first: at once with a saved token, otherwise through Google in your browser.
                    client.request("authenticate", ["methodId": AntigravityAcp.authMethod]) { [weak self] result in
                        Task { @MainActor in
                            guard let self else { return }
                            if case .failure(let error) = result {
                                return self.acpFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                            }
                            self.onAntigravitySignedIn?()
                            self.openAcpSession(id, client, bridge: bridge, prompt: prompt, executable: executable, signedIn: true)
                        }
                    }
                }
            }
        }
    }

    /// Runs the terminal sign-in an agent you added asked for (`acpTerminalSignIns`) in a Terminal window of its own; the
    /// next turn starts the agent again, which then reads the saved login. False when there is none.
    @discardableResult
    func signInAcpInTerminal(profileID: String) -> Bool {
        guard let method = acpTerminalSignIns[profileID], let agent = CustomAgents.agent(for: profileID) else { return false }
        let intro = "echo " + TerminalLauncher.shellQuote(tr("accounts.reauthIntro", agent.name))
        do {
            try TerminalLauncher.run(command: intro + " && " + agent.terminalSignIn(method),
                                     in: FileManager.default.homeDirectoryForCurrentUser.path, name: "nook-login-\(profileID)")
        } catch {
            ToastCenter.shared.error(tr("accounts.terminalFailed", error.localizedDescription))
            return false
        }
        acpTerminalSignIns[profileID] = nil
        return true
    }

    /// The agent an ACP session runs, for what Nook learns of it across sessions (`acpForks`): the agent and the account
    /// or agent you added (`profileID`).
    static func acpAgentKey(_ run: WorkspaceRun) -> String { run.provider.rawValue + "|" + run.profileID }

    /// Whether the agent copies a conversation itself (Claude Code's `--fork-session`, an ACP agent's `session/fork` as
    /// its last `initialize` offered), so a fork or a side chat keeps the conversation instead of a summary of it. Not for
    /// an agent that may run over a server of its own instead (OpenCode's `opencode serve`): that path does not copy.
    func forksNatively(_ run: WorkspaceRun) -> Bool {
        let capabilities = run.provider.capabilities
        if capabilities.nativeFork { return true }
        return run.provider.usesACP && capabilities.serverTransport == .none && acpForks[Self.acpAgentKey(run)] == true
    }

    /// A new session, or the earlier one continued: resumed when the agent offers it, else loaded again (its replay is
    /// dropped: Nook keeps the timeline itself). A fork (`forkNext`) is copied with `session/fork`.
    /// A session the agent does not know any more starts anew (said in the timeline), and one that needs you to sign in
    /// signs in through the agent's own method first; each once.
    private func openAcpSession(_ id: UUID, _ client: AcpClient, bridge: (command: String, args: [String], env: [String: String])?,
                                prompt: String?, executable: String, signedIn: Bool = false) {
        guard let run = run(id) else { return }
        let capabilities = client.sessionCapabilities
        // A fork of a session this agent can no longer copy (it did when the fork was made): it starts from a summary, so
        // the original's conversation is never written to.
        if forkNext.contains(id), run.providerSessionID != nil, !capabilities.fork {
            forkNext.remove(id)
            update(id) { $0.providerSessionID = nil }
            let carried = carryOverConversation(id, prompt: prompt ?? warmPrompts.removeValue(forKey: id))
            return openAcpSession(id, client, bridge: bridge, prompt: carried, executable: executable, signedIn: signedIn)
        }
        let forking = forkNext.contains(id) && run.providerSessionID != nil
        let loadID = capabilities.continues || forking ? run.providerSessionID : nil
        if run.providerSessionID != nil, loadID == nil {
            append(id, RunEvent(kind: .system, text: tr("ws.acp.noLoad", run.provider.displayName)))
        }
        // A session Nook has no conversation of yet (one the agent listed) is loaded with its replay, which fills the
        // timeline; otherwise it is resumed without one when the agent can.
        let fillsTimeline = loadID != nil && !forking && capabilities.load
            && !timeline(id).contains { $0.kind == .user || $0.kind == .assistant }
        let method = loadID == nil ? "session/new" : forking ? "session/fork" : fillsTimeline ? "session/load" : capabilities.continueMethod
        client.replaying = method == "session/load"
        client.keepsReplay = fillsTimeline
        acpReplays[id] = fillsTimeline ? AcpReplay() : nil
        let params = AcpRPC.sessionParams(cwd: run.workingDirectory, bridge: bridge, loadID: loadID,
                                          sessionServers: SessionMCP.acpServers(sessionMCPLaunch(run)?.servers ?? [],
                                                                                http: capabilities.mcpHTTP))
        // A load also ends when its replay has gone quiet: some agents never answer it (see `AcpClient.load`).
        let open: (@escaping (Result<JSONBox, CodexAppServerError>) -> Void) -> Void = { completion in
            if method == "session/load" { client.load(method, params, completion: completion) } else {
                client.request(method, params, timeout: RPCDeadline.openSession, completion: completion)
            }
        }
        open { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                client.replaying = false
                client.keepsReplay = false
                self.finishAcpReplay(id)
                switch result {
                case .failure(let error):
                    guard self.acpClients[id] === client, client.isRunning else {
                        return self.acpFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                    }
                    let message = error.localizedDescription
                    if loadID != nil, AgentErrorText.sessionGone(message) {
                        self.append(id, RunEvent(kind: .system, text: tr("ws.acp.noLoad", run.provider.displayName)))
                        self.update(id) { $0.providerSessionID = nil }
                        // The new conversation starts from what happened so far, with the message waiting for it.
                        let waiting = prompt ?? self.warmPrompts.removeValue(forKey: id)
                        let carried = self.carryOverConversation(id, prompt: waiting)
                        return self.openAcpSession(id, client, bridge: bridge, prompt: carried, executable: executable, signedIn: signedIn)
                    }
                    // An agent Nook has no sign-in of its own for (one you added) that signs in only in a terminal: the
                    // failed turn offers "Sign in again", which runs its sign-in in a Terminal window (`signInAcpInTerminal`).
                    if AgentErrorText.needsSignIn(message), client.authMethods.isEmpty, !AgentSignInFailure.canSignInAgain(run.provider),
                       let method = client.terminalSignIn {
                        self.acpTerminalSignIns[run.profileID] = method
                    }
                    if !signedIn, AgentErrorText.needsSignIn(message), let method = client.authMethods.first {
                        // The agent signs in its own way (a browser page, a key from the environment), then the session opens.
                        return client.request("authenticate", ["methodId": method]) { [weak self] result in
                            Task { @MainActor in
                                guard let self else { return }
                                if case .failure(let error) = result {
                                    return self.acpFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                                }
                                self.openAcpSession(id, client, bridge: bridge, prompt: prompt, executable: executable, signedIn: true)
                            }
                        }
                    }
                    self.acpFailed(id, client, error, prompt: prompt ?? self.warmPrompts[id], executable: executable)
                case .success(let response):
                    // A fork answers with the copy's own id; it goes on apart from the original from now on.
                    if forking { self.forkNext.remove(id) }
                    let session = (response.dictionary["sessionId"] as? String) ?? (forking ? nil : loadID)
                    client.sessionID = session
                    client.freshSession = loadID == nil
                    if let session { self.update(id) { $0.providerSessionID = session } }
                    self.configureAcpSession(id, client, response.dictionary)
                    if let next = prompt ?? self.warmPrompts.removeValue(forKey: id) {
                        self.sendAcpPrompt(id, client, prompt: next)
                    } else {
                        self.scheduleAcpIdleClose(id)
                        self.applyAcpSettings(id, client) {}
                    }
                }
            }
        }
    }

    /// The replayed conversation becomes the timeline's first messages.
    private func finishAcpReplay(_ id: UUID) {
        guard let replay = acpReplays.removeValue(forKey: id) else { return }
        for message in replay.finished {
            append(id, RunEvent(kind: message.side == .user ? .user : .assistant, text: message.text, state: .done))
        }
    }

    /// What the session offers and starts with. The run's model, effort and mode are set before each prompt (see
    /// `applyAcpSettings`), and at once when you pick one during a turn (see `applyLive`).
    private func configureAcpSession(_ id: UUID, _ client: AcpClient, _ response: [String: Any]) {
        client.sessionInfo = response
        client.appliedModel = AcpSessionSettings.currentModel(response)
        client.appliedMode = AcpSessionSettings.currentMode(response)
        client.appliedEffort = AcpSessionSettings.currentEffort(response)
        client.startingEffort = client.appliedEffort
        client.startingMode = client.appliedMode
        learnSessionOptions(id, response)
    }

    /// The models and thinking levels a session offers, for the menus.
    private func learnSessionOptions(_ id: UUID, _ info: [String: Any]) {
        guard let run = run(id) else { return }
        learnModels(run.provider, AgentModelCatalog.acp(info), profileID: run.profileID)
        learnEfforts(run.provider, AcpSessionSettings.effortLevels(info), profileID: run.profileID)
    }

    /// The config options the agent sent (all of them): a new model can bring other thinking levels, and start at a
    /// level of its own, which is then set again before the prompt.
    private func updateAcpOptions(_ id: UUID, _ client: AcpClient, _ options: [[String: Any]]?) {
        guard let options else { return }
        client.sessionInfo = AcpSessionSettings.updating(client.sessionInfo, configOptions: options)
        if let effort = AcpSessionSettings.currentEffort(client.sessionInfo) { client.appliedEffort = effort }
        learnSessionOptions(id, client.sessionInfo)
    }

    /// The mode the run asks for: Antigravity's follows the session's rights, the others only know Plan mode.
    private func wantedAcpMode(_ run: WorkspaceRun, _ client: AcpClient) -> String? {
        if run.provider == .antigravity {
            return AntigravityAcp.mode(run.mode, permission: run.permission,
                                       offersAuto: AcpSessionSettings.offers(mode: "auto", info: client.sessionInfo))
        }
        return AcpSessionSettings.mode(plan: run.mode == .plan, info: client.sessionInfo, starting: client.startingMode)
    }

    /// Sets the run's model, effort and mode on the session, each answered before the next, then calls `done`. The next
    /// step is worked out again after each answer: the options a reply brings (another model's levels) count.
    func applyAcpSettings(_ id: UUID, _ client: AcpClient, then done: @escaping () -> Void) {
        client.afterSettings.append(done)
        guard !client.applyingSettings else { return }
        client.applyingSettings = true
        stepAcpSettings(id, client, round: 0)
    }

    private func finishAcpSettings(_ client: AcpClient) {
        client.applyingSettings = false
        let callbacks = client.afterSettings
        client.afterSettings.removeAll()
        for callback in callbacks { callback() }
    }

    private func stepAcpSettings(_ id: UUID, _ client: AcpClient, round: Int) {
        // Each setting is asked for at most a few times, whatever the agent answers.
        guard round < 6, let run = run(id), let session = client.sessionID else { return finishAcpSettings(client) }
        let info = client.sessionInfo
        // "Default" returns to the level the session started with.
        let steps = AcpSessionSettings.steps(session: session, info: info, model: run.model, appliedModel: client.appliedModel,
                                             effort: run.effort ?? client.startingEffort, appliedEffort: client.appliedEffort,
                                             mode: wantedAcpMode(run, client), appliedMode: client.appliedMode)
        guard let step = steps.first else { return finishAcpSettings(client) }
        client.request(step.method, step.params, tracksConfig: true) { [weak self] result, superseded in
            Task { @MainActor in
                // The agent announced newer options while this was on its way: those count, not the ones in this answer.
                let result = superseded ? result.map { _ in JSONBox([String: Any]()) } : result
                guard let self, self.acpClients[id] === client, client.isRunning else {
                    client.applyingSettings = false
                    client.afterSettings.removeAll()
                    return
                }
                switch (result, step.target) {
                case (.success(let response), .model(let model)):
                    client.appliedModel = model
                    self.updateAcpOptions(id, client, response.dictionary["configOptions"] as? [[String: Any]])
                case (.success(let response), .effort(let effort)):
                    self.updateAcpOptions(id, client, response.dictionary["configOptions"] as? [[String: Any]])
                    // Asked once: an agent that keeps its own level is not asked again and again.
                    client.appliedEffort = effort
                case (.success(let response), .mode(let mode)):
                    client.appliedMode = mode
                    self.updateAcpOptions(id, client, response.dictionary["configOptions"] as? [[String: Any]])
                case (.failure, .effort(let effort)):
                    // The session goes on at the level it has.
                    client.appliedEffort = effort
                case (.failure, .model(let model)):
                    // Said once: the session goes on with the model it has.
                    client.appliedModel = model
                    let name = self.offeredModels(run.provider, profileID: run.profileID).first { $0.id == model }?.name ?? model
                    self.append(id, RunEvent(kind: .system, text: tr("ws.acp.modelFailed", run.provider.displayName, name)))
                case (.failure, .mode(let mode)):
                    client.appliedMode = mode
                }
                self.stepAcpSettings(id, client, round: round + 1)
            }
        }
    }

    private func sendAcpPrompt(_ id: UUID, _ client: AcpClient, prompt: String) {
        applyAcpSettings(id, client) { [weak self] in
            guard let self, self.acpClients[id] === client else { return }
            // Stopped while the model was being set: the prompt never went.
            if self.turns[id]?.stopping == true { return self.acpStopped(id) }
            self.promptAcp(id, client, prompt: prompt)
        }
    }

    private func promptAcp(_ id: UUID, _ client: AcpClient, prompt: String) {
        guard let run = run(id), let session = client.sessionID else { return }
        var text = prompt
        // Your instructions, and how to use Nook's tools when the bridge is attached (as Claude Code and Codex get them), go
        // with the first prompt of a newly created session; the plan line with every prompt in Plan mode.
        let instructions = AgentCredits.launchInstructions(launchInstructions(run), bridgeNote: bridge(for: id)?.note)
        if client.freshSession, !instructions.isEmpty { text = instructions + "\n\n" + text }
        client.freshSession = false
        if run.mode == .plan { text = "Create a plan only; do not make any changes.\n\n" + text }
        // Pictures you added (their paths end the message) also go as pictures, or links, the agent can open itself.
        let pictures = ImageAttachment.splittingPaths(from: prompt).images
        let attachments = AcpRPC.attachments(pictures, images: client.sessionCapabilities.images) { try? Data(contentsOf: $0) }
        client.request("session/prompt", AcpRPC.promptParams(sessionID: session, text: text, attachments: attachments)) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    // Closed by Stop (or by force after it): that is not an error of the agent.
                    guard self.acpClients[id] === client, let state = self.turns[id] else { return }
                    if state.stopping { return self.acpStopped(id) }
                    // The process ended: `acpExited` says so with its exit status and what it wrote.
                    if case .exited = error { return }
                    self.failAcpTurn(id, WorkspaceManager.cleanError(error.localizedDescription, status: 1))
                case .success(let response):
                    let stop = AcpRPC.stop(response.dictionary)
                    self.showThoughtAsReply(id, client)
                    if self.continueSilentTurn(id, client, reason: stop.reason, usage: stop.usage) { return }
                    self.finishAcpTurn(id, reason: stop.reason, usage: stop.usage)
                }
            }
        }
    }

    /// The answer to a prompt an earlier Nook sent (`SessionKeeper`): only that one says why the turn stopped.
    func acpKeptTurnEnded(_ id: UUID, _ answer: JSONBox) {
        guard answer.dictionary["stopReason"] != nil, turns[id] != nil else { return }
        let stop = AcpRPC.stop(answer.dictionary)
        finishAcpTurn(id, reason: stop.reason, usage: stop.usage)
    }

    /// Antigravity sometimes writes its whole answer as thinking and ends the turn with no message. Asking it to carry
    /// on only repeats that, so the thought becomes the reply.
    private func showThoughtAsReply(_ id: UUID, _ client: AcpClient) {
        guard run(id)?.provider == .antigravity, acpClients[id] === client, let state = turns[id], !state.unprompted,
              !state.acpReplied, !state.stopping, state.acpToolCalls == 0 else { return }
        let thought = state.acpThought.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !thought.isEmpty else { return }
        pauseLive(id)
        append(id, RunEvent(kind: .assistant, text: thought, state: .done))
        turns[id]?.acpReplied = true
    }

    /// Antigravity ended the turn without a word: it is asked to carry on in the same turn instead (see
    /// `AntigravityAcp.shouldContinue`). False when the turn really ends here.
    private func continueSilentTurn(_ id: UUID, _ client: AcpClient, reason: String, usage: TurnUsage) -> Bool {
        guard run(id)?.provider == .antigravity, acpClients[id] === client, let state = turns[id], !state.unprompted,
              AntigravityAcp.shouldContinue(reason: reason, replied: state.acpReplied, stopping: state.stopping,
                                            continuations: state.acpContinuations) else { return false }
        turns[id]?.acpContinuations += 1
        update(id) { $0.usage.add(usage) }
        append(id, RunEvent(kind: .system, text: tr("ws.antigravity.continue")))
        sendAcpPrompt(id, client, prompt: AntigravityAcp.continuation(toolCalls: state.acpToolCalls))
        return true
    }

    func stopAcpTurn(_ id: UUID) -> Bool {
        guard let client = acpClients[id], run(id)?.status.isActive == true else { return false }
        // Pressing Stop again changes nothing: the first one is still on its way.
        if turns[id]?.stopping == true { return true }
        turns[id]?.stopping = true
        // The agent waits for an answer to what it asked: it gets "cancelled", or it never ends its turn.
        cancelAcpRequests(id, client)
        expireApprovals(id)
        append(id, RunEvent(kind: .system, text: tr("ws.event.stopping")))
        if let session = client.sessionID {
            // The prompt request then ends with stopReason "cancelled".
            client.notify("session/cancel", ["sessionId": session])
            // A turn the agent started by itself has no prompt request to end it: it ends here.
            if turns[id]?.unprompted == true {
                acpWakeFinish.removeValue(forKey: id)?.cancel()
                finishAcpTurn(id, reason: "cancelled", usage: TurnUsage())
            }
        } else {
            client.stop()
        }
        return true
    }

    /// Answers the permission requests of this session that still wait, as cancelled.
    private func cancelAcpRequests(_ id: UUID, _ client: AcpClient?) {
        for pending in approvals[id] ?? [] {
            guard let request = acpRequests.removeValue(forKey: pending.id) else { continue }
            client?.respond(request.rpcID, request.call.kind == AcpRPC.elicitationKind ? AcpRPC.elicitationOutcome(nil) : AcpRPC.cancelledOutcome)
        }
    }

    func closeAcpClient(_ id: UUID) {
        acpIdleClose[id]?.cancel()
        acpIdleClose[id] = nil
        acpRestartAfterTurn.remove(id)
        acpWakeFinish.removeValue(forKey: id)?.cancel()
        acpWakeBuffer[id] = nil
        acpReplays[id] = nil
        cancelAcpRequests(id, acpClients[id])
        acpClients.removeValue(forKey: id)?.stop()
    }

    func decideAcp(_ runID: UUID, requestID: String, _ decision: Decision) -> Bool {
        guard let request = acpRequests.removeValue(forKey: requestID) else { return false }
        let pending = approvals[runID]?.first { $0.id == requestID }
        acpClients[runID]?.respond(request.rpcID, request.call.kind == AcpRPC.elicitationKind
                                       ? AcpRPC.elicitationOutcome(decision != .deny)
                                       : AcpRPC.permissionOutcome(request.options, allow: decision != .deny, always: decision == .always))
        approvals[runID]?.removeAll { $0.id == requestID }
        recap?.decision(allowed: decision != .deny)
        if let pending { mutateEvent(runID, pending.eventID) { $0.state = decision == .deny ? .denied : .allowed } }
        if approvals[runID]?.isEmpty ?? true { update(runID) { $0.move(to: .running) } }
        onApprovalGone?(requestID)
        return true
    }

    // MARK: Updates

    func handleAcp(_ id: UUID, _ client: AcpClient, _ message: CodexRPCMessage, _ events: [AcpEvent]) {
        guard acpClients[id] === client, !events.isEmpty else { return }
        // The conversation a loaded session replays into an empty timeline (see openAcpSession).
        if acpReplays[id] != nil, client.replaying {
            for event in events { acpReplays[id]?.add(event) }
            for case .permission(let rpcID, _, _) in events { client.respond(rpcID, AcpRPC.cancelledOutcome) }
            for case .elicitation(let rpcID, _, _, _) in events { client.respond(rpcID, AcpRPC.elicitationOutcome(nil)) }
            for case .unsupportedRequest(let rpcID) in events { client.respondError(rpcID, message: "Nook does not provide this to agents.") }
            let settings = events.filter(\.isSessionState)
            if !settings.isEmpty { applyAcp(id, client, settings) }
            return
        }
        // What the session offers counts at once, in a turn or not.
        let settings = events.filter(\.isSessionState)
        if !settings.isEmpty { applyAcp(id, client, settings) }
        let work = events.filter { !$0.isSessionState }
        guard !work.isEmpty else { return }
        if turns[id] == nil, client.sessionID != nil, !client.replaying, run(id)?.status.isActive != true {
            // After its turn: kept until the agent shows it is really working again.
            // A request needs its answer now, turn or not.
            for case .unsupportedRequest(let rpcID) in work { client.respondError(rpcID, message: "Nook does not provide this to agents.") }
            acpWakeBuffer[id, default: []] += work.filter { if case .unsupportedRequest = $0 { return false } else { return true } }
            guard work.contains(where: \.isWakeEvidence) else { return }
            wakeAcp(id)
            let buffered = acpWakeBuffer.removeValue(forKey: id) ?? []
            applyAcp(id, client, buffered)
        } else {
            applyAcp(id, client, work)
        }
        if turns[id]?.unprompted == true { armAcpWakeFinish(id) }
    }

    /// The agent carries on by itself (background work it waited for finished): its updates become a live turn. ACP has
    /// no reply that ends such a turn; it ends after three quiet seconds with nothing still running.
    private func wakeAcp(_ id: UUID) {
        guard var run = run(id) else { return }
        acpIdleClose[id]?.cancel()
        acpIdleClose[id] = nil
        var state = TurnState()
        state.unprompted = true
        turns[id] = state
        append(id, RunEvent(kind: .system, text: tr("ws.wake.background"), tool: "wake"))
        if run.status == .completed || run.status == .failed || run.status == .stopped { run.move(to: .preparing) }
        run.move(to: .running)
        run.turnStartedAt = turnStart(id, continuing: true)
        replace(run)
    }

    private func armAcpWakeFinish(_ id: UUID) {
        acpWakeFinish[id]?.cancel()
        acpWakeFinish[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self, let state = self.turns[id], state.unprompted, !state.finished else { return }
            let running = state.timeline.runningCalls.contains { eventID in
                self.timeline(id).first { $0.id == eventID }?.state == .running
            }
            // Still a tool at work, or waiting on you: not over yet.
            if running || self.approvals[id]?.isEmpty == false { return self.armAcpWakeFinish(id) }
            self.acpWakeFinish[id] = nil
            self.finishAcpTurn(id, reason: "end_turn", usage: TurnUsage())
        }
    }

    private func applyAcp(_ id: UUID, _ client: AcpClient, _ events: [AcpEvent]) {
        for event in events {
            for read in turns[id]?.acpOpenReads.settle(after: event) ?? [] {
                feed(id, .toolUpdated(id: read, state: .done))
            }
            switch event {
            case .messageChunk(let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { turns[id]?.acpReplied = true }
                if let reply = turns[id]?.acpReply, reply.count <= FailureClassifier.limitReplyLength {
                    turns[id]?.acpReply = reply + text
                }
                feed(id, .textDelta(text))
            case .thoughtChunk(let text):
                turns[id]?.acpThought += text
                feed(id, .thinkingDelta(text))
            case .toolCall(let call):
                // Only the words after the last tool call can be a limit notice that ends the turn.
                turns[id]?.acpReply = ""
                // An edit's changes go in as the input Nook's edit rows read (see AcpToolCall.editInput), a read's file as its path.
                let input = call.subagentInput ?? call.editInput ?? call.readInput
                feed(id, .toolStarted(AgentToolCall(id: call.id, name: call.toolName, title: call.title.isEmpty ? call.toolName : call.title,
                                                    detail: input.map { ToolSummary.json($0.object) }, input: input,
                                                    output: call.output, state: Self.state(call.status) ?? .running, paths: call.paths)))
            case .toolCallUpdate(let call):
                feed(id, .toolUpdated(id: call.id, title: call.title, output: call.output, state: Self.state(call.status), paths: call.paths,
                                      input: call.subagentInput ?? call.editInput))
            case .plan(let steps):
                setTasks(id, steps)
            case .usage(let used, let size, let cost):
                turns[id]?.lastContext = used
                if size > 0 { turns[id]?.contextWindow = size }
                if let cost { turns[id]?.acpCost = cost }
            case .permission(let rpcID, let call, let options):
                guard let run = run(id) else { continue }
                if AcpRPC.autoAllows(call, permission: run.permission, mode: run.mode) {
                    client.respond(rpcID, AcpRPC.permissionOutcome(options, allow: true, always: false))
                } else {
                    presentAcpPermission(id, rpcID: rpcID, call: call, options: options)
                }
            case .elicitation(let rpcID, let server, let message, let isConfirmation):
                // A form with fields: declined at once, so the agent and its server do not wait on it.
                guard isConfirmation else {
                    client.respond(rpcID, AcpRPC.elicitationOutcome(false))
                    append(id, RunEvent(kind: .system, text: tr("ws.elicitation.declined", server.isEmpty ? "MCP" : server)))
                    continue
                }
                pauseLive(id)
                let requestID = PermissionRequestID.scoped("acp", session: id, native: rpcID.text)
                acpRequests[requestID] = (rpcID, [], AcpToolCall(id: requestID, title: message, kind: AcpRPC.elicitationKind,
                                                                 status: nil, input: nil, output: "", paths: []))
                presentMcpRequest(id, requestID: requestID, server: server, tool: "", message: message, arguments: [:], suggestions: nil)
            case .unsupportedRequest(let rpcID):
                client.respondError(rpcID, message: "Nook does not provide this to agents.")
            case .userChunk:
                // Only a replay carries your own words back (see openAcpSession).
                break
            case .commands(let commands):
                offerCommands(id, commands)
            case .configOptions(let options):
                updateAcpOptions(id, client, options.object as? [[String: Any]])
            case .currentMode(let mode):
                // The agent left a mode by itself (out of plan mode, say): the run's mode is set again before the next prompt.
                client.appliedMode = mode
            }
        }
    }

    private static func state(_ status: String?) -> RunEvent.State? {
        switch status {
        case "completed": return .done
        case "failed": return .failed
        case "pending", "in_progress": return .running
        default: return nil
        }
    }

    private func presentAcpPermission(_ id: UUID, rpcID: RPCID, call: AcpToolCall, options: [AcpPermissionOption]) {
        let requestID = PermissionRequestID.scoped("acp", session: id, native: rpcID.text)
        var input = call.input?.dictionary ?? [:]
        if input["command"] == nil, call.kind == "execute", !call.title.isEmpty { input["command"] = call.title }
        let summary = call.title.isEmpty ? call.toolName : call.title
        let event = RunEvent(kind: .approval, text: summary, tool: call.toolName, callID: requestID, detail: ToolSummary.json(input), state: .pending)
        append(id, event)
        // "Always" only when the agent offers an allow-always option.
        let always = options.contains { $0.kind == "allow_always" }
        let pending = PendingPermission(id: requestID, runID: id, tool: call.toolName, summary: summary, input: JSONBox(input),
                                        suggestions: always ? JSONBox(["always"]) : nil, eventID: event.id, created: Date())
        acpRequests[requestID] = (rpcID, options, call)
        approvals[id, default: []].append(pending)
        update(id) { $0.move(to: .waitingApproval) }
        if let run = run(id) { onApproval?(run, pending) }
    }

    private func finishAcpTurn(_ id: UUID, reason: String, usage reported: TurnUsage) {
        pauseLive(id)
        let state = turns[id]
        var usage = reported
        usage.contextTokens = state?.lastContext
        usage.contextWindow = state?.contextWindow
        if let cost = state?.acpCost { usage.reportedCostUSD = cost }
        if usage.durationSeconds == nil, let started = state?.started { usage.durationSeconds = Date().timeIntervalSince(started) }
        turns[id] = nil
        let stopped = (state?.stopping ?? false) || reason == "cancelled"
        // Antigravity ends a turn its quota stopped as a normal one, with the limit as its reply ("Usage Limit Reached…
        // Your limit will reset in 4 hours"): that turn failed on a usage limit, as a Claude Code turn would.
        let limit = stopped ? nil : state.flatMap { FailureClassifier.limitReply($0.acpReply) }
        let refused = !stopped && reason == "refusal"
        let failed = refused || limit != nil
        update(id) { run in
            run.usage.add(usage)
            if stopped {
                run.move(to: .stopped)
            } else if failed {
                run.move(to: .failed, detail: limit != nil ? tr("agents.notice.limit") : reason)
            } else {
                run.move(to: .completed)
            }
        }
        if stopped { append(id, RunEvent(kind: .system, text: tr("ws.event.stopped"))) }
        if reason == "max_tokens" || reason == "max_turn_requests" { append(id, RunEvent(kind: .system, text: tr("ws.acp.limit"))) }
        if refused { append(id, RunEvent(kind: .error, text: tr("ws.acp.refused"))) }
        if let limit {
            limitedTurns[id] = .some(limit.resetAt)
            append(id, RunEvent(kind: .system, text: Self.limitText(limit.resetAt), tool: "limit"))
        }
        // A turn that ends without a word should not look like an answer.
        if !stopped, !failed, let state, !state.acpReplied, !state.unprompted {
            append(id, RunEvent(kind: .system, text: tr("ws.acp.silent", run(id)?.provider.displayName ?? "")))
        }
        append(id, RunEvent(kind: .result, text: resultLine(usage, denials: 0, for: id), state: failed ? .failed : .done))
        expireApprovals(id)
        turnDidFinish(id)
        scheduleGitRefresh(id, delay: 0.5)
        if acpRestartAfterTurn.remove(id) != nil { closeAcpClient(id) }
        if !sendPendingNow(id) { sendQueued(id) }
        scheduleAcpIdleClose(id)
    }

    /// An idle session closes after a while; the next message loads it again in a new process. An agent that cannot load
    /// a session stays open instead: closing it would lose the conversation.
    private func scheduleAcpIdleClose(_ id: UUID) {
        acpIdleClose[id]?.cancel()
        if let client = acpClients[id], !client.sessionCapabilities.continues { return }
        let seconds = idleSeconds(id, Self.acpIdleSeconds)
        acpIdleClose[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.run(id)?.status.isActive != true else { return }
            self.closeAcpClient(id)
        }
    }

    // MARK: Failures

    /// Starting failed. Gemini CLI without ACP (an older version) uses its headless mode from now on.
    private func acpFailed(_ id: UUID, _ client: AcpClient, _ error: CodexAppServerError, prompt: String?, executable: String) {
        guard acpClients[id] === client else { return }
        acpClients[id] = nil
        client.stop()
        warmPrompts[id] = nil
        if turns[id]?.stopping == true { return acpStopped(id) }
        // Warming up failed with no message waiting: remember a Gemini without ACP, and the next message starts it again.
        guard let prompt else {
            if run(id)?.provider == .gemini, client.sessionID == nil { acpFallback.insert(executable) }
            return
        }
        if run(id)?.provider == .gemini, client.sessionID == nil {
            acpFallback.insert(executable)
            turns[id] = nil
            append(id, RunEvent(kind: .system, text: tr("ws.acp.fallback")))
            launchTurn(id, prompt: prompt, executable: executable, showPrompt: false)
            return
        }
        // The server's own log ("Authenticate called…") is not a sign-in error.
        let raw = error.localizedDescription
        let shown = AgentLogLines.withoutLog(raw.components(separatedBy: "\n")).joined(separator: "\n")
        // A sign-in command to name only when the agent has one (an ACP agent you added signs in its own way).
        let command = run(id)?.provider.kind.loginCommand ?? ""
        let login = shown.lowercased().contains("auth") && !command.isEmpty ? " " + tr("ws.acp.login", command) : ""
        failAcpTurn(id, WorkspaceManager.cleanError(raw, status: 1) + login)
    }

    func acpExited(_ id: UUID, _ client: AcpClient, status: Int32, stderr: String, prompt: String, executable: String) {
        guard acpClients[id] === client else { return }
        acpClients[id] = nil
        acpIdleClose[id]?.cancel()
        acpIdleClose[id] = nil
        warmPrompts[id] = nil
        guard let state = turns[id], !state.finished else { return }
        if run(id)?.provider == .gemini, client.sessionID == nil, !state.stopping {
            acpFallback.insert(executable)
            turns[id] = nil
            append(id, RunEvent(kind: .system, text: tr("ws.acp.fallback")))
            launchTurn(id, prompt: prompt, executable: executable, showPrompt: false)
            return
        }
        if state.stopping { return acpStopped(id) }
        pauseLive(id)
        cancelAcpRequests(id, nil)
        expireApprovals(id)
        turns[id] = nil
        let detail = WorkspaceManager.cleanError(stderr, status: status)
        update(id) { $0.move(to: .failed, detail: detail) }
        append(id, RunEvent(kind: .error, text: detail))
        turnDidFinish(id)
    }

    /// The turn you stopped is over, also when the agent closed instead of answering the cancel.
    private func acpStopped(_ id: UUID) {
        pauseLive(id)
        expireApprovals(id)
        turns[id] = nil
        settleOpenWork(id, reason: .stopped)
        update(id) { $0.move(to: .stopped) }
        append(id, RunEvent(kind: .system, text: tr("ws.event.stopped")))
        sendPendingNow(id)
    }

    private func failAcpTurn(_ id: UUID, _ message: String) {
        pauseLive(id)
        cancelAcpRequests(id, acpClients[id])
        expireApprovals(id)
        turns[id] = nil
        update(id) { $0.move(to: .failed, detail: message) }
        append(id, RunEvent(kind: .error, text: message))
        noteFailure(id, text: message)
        turnDidFinish(id)
    }
}
