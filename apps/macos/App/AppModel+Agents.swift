import AppKit

/// An agent, account and model picked in the composer of a session Nook does not run yet. Sending continues the
/// conversation in Nook with this choice.
struct AgentChoice: Equatable {
    var provider: RunProvider
    var profileID: String
    var model: String
}

/// The mode, permissions and reasoning effort picked in the composer of a session Nook does not run yet: the session
/// Nook continues it in starts with these, as one Nook started itself would. `permission` and `effort` nil: the defaults.
struct AgentTurnSettings: Equatable {
    var mode: ExecutionMode = .agent
    var permission: PermissionPolicy?
    var effort: String?
}

/// Controlling agents from the Agents tab, without a terminal: continue or take over a running session, resume an
/// earlier one, end a process, and start new sessions. Nook runs Claude Code and Codex itself (headless, as workspace
/// sessions), so every conversation can be continued here, with approvals, stop, and settings in the tab.
extension AppModel {
    /// The headless agent Nook can run for this kind, if it is installed.
    func nookProvider(for kind: AgentKind?) -> RunProvider? {
        // Antigravity's own conversations live in the Antigravity app (answered through agentapi); Nook's Antigravity
        // sessions run on the separate ACP server and cannot load them.
        guard let kind, kind != .antigravity, let provider = RunProvider(kind: kind), history.executables[kind] != nil else { return nil }
        return provider
    }

    /// The agent's own conversation id for a running session: from its hooks, or for a session Nook only sees as a
    /// process, the most recent transcript of that agent in the same folder.
    func conversationID(for session: AgentSession) -> String? {
        if let own = session.ownConversationID { return own }
        guard let kind = AgentKind(agentName: session.name), !session.cwd.isEmpty else { return nil }
        // The same agent and folder can run under another account: only a transcript of this session's own account counts.
        let account = profile(for: session)?.id
        return history.sessions.first { $0.agent == kind && $0.cwd == session.cwd && (account == nil || $0.profileID == account) }?.sessionID
    }

    /// You marked this chat as finished while it still read as busy (a turn that hangs): it is finished, not working.
    func isSettledWhileBusy(_ session: AgentSession) -> Bool {
        FinishedSessions.shared.isMarkedWhileBusy(FinishedSessions.key(session: session))
    }

    /// You marked this chat as finished.
    func isMarkedFinished(_ session: AgentSession) -> Bool {
        FinishedSessions.shared.contains(FinishedSessions.key(session: session))
    }

    /// Can Nook continue this running session's conversation itself?
    func canTakeOver(_ session: AgentSession) -> Bool {
        nookProvider(for: AgentKind(agentName: session.name)) != nil && !session.cwd.isEmpty && conversationID(for: session) != nil
    }

    /// The Nook session that continues this session's conversation (as it was, or as a copy). The lists hide such a
    /// session, unless its own app still waits for you there (`AgentSessionRegistry.isContinuedInNook`).
    func continuingRun(for session: AgentSession) -> WorkspaceRun? {
        guard let conversation = session.ownConversationID, !conversation.isEmpty else { return nil }
        let family = AgentSessionRecord.family(session.name)
        return workspace.runs.first { run in
            !run.archived && AgentSessionRecord.family(run.provider.displayName) == family && run.isConversation(conversation)
        }
    }

    /// Can Nook send a reply or follow-up message to this session (either directly or by adopting it)?
    func canReply(to session: AgentSession) -> Bool {
        if canTakeOver(session) { return true }
        if AgentKind(agentName: session.name) == .antigravity {
            return AntigravityClient.isAvailable && conversationID(for: session) != nil
        }
        return false
    }

    func canEnd(_ session: AgentSession) -> Bool {
        hub.processID(for: session) != nil
    }

    func canContinueInNook(_ session: PastSession) -> Bool {
        (nookProvider(for: session.agent) != nil || summaryProvider(for: session.agent) != nil) && !session.cwd.isEmpty
    }

    /// The agent Nook runs for a kind whose own conversations it cannot load (Antigravity's live in its app): such a past
    /// session continues in a new conversation that starts from its transcript.
    func summaryProvider(for kind: AgentKind) -> RunProvider? {
        guard nookProvider(for: kind) == nil, let provider = RunProvider(kind: kind), history.executables[kind] != nil else { return nil }
        return provider
    }

    /// Can Nook resume or send a message to this past session?
    func canReply(to session: PastSession) -> Bool {
        if session.agent == .antigravity, AntigravityClient.isAvailable, !session.sessionID.isEmpty { return true }
        return canContinueInNook(session)
    }

    /// Sends a reply into an active agent session (or adopts it into Workspace if supported). `choice`: another agent,
    /// account or model picked in the composer; the conversation continues in Nook with that one.
    func reply(to session: AgentSession, message: String, choice: AgentChoice? = nil,
               settings: AgentTurnSettings? = nil) async throws {
        if AgentKind(agentName: session.name) == .antigravity {
            guard let convID = conversationID(for: session) else {
                throw NookError(tr("agents.nook.noConversation"))
            }
            try await AntigravityClient.sendMessage(conversationID: convID, message: message)
            return
        }
        try await continueInNook(session, message: message, choice: choice, settings: settings)
    }

    /// Resumes an earlier session or sends a message to it.
    func reply(to session: PastSession, message: String, choice: AgentChoice? = nil,
               settings: AgentTurnSettings? = nil) async throws {
        // Antigravity's own conversation goes on in its app while that runs; otherwise in Nook, from its transcript.
        if session.agent == .antigravity, AntigravityClient.isAvailable {
            guard !session.sessionID.isEmpty else {
                throw NookError(tr("agents.nook.noConversation"))
            }
            try await AntigravityClient.sendMessage(conversationID: session.sessionID, message: message)
            return
        }
        try await continueInNook(session, message: message, choice: choice, settings: settings)
    }

    /// Continues a session that runs in a terminal (or ran there) in Nook.
    /// - By default the terminal session is left alone. A Claude Code session that still runs, or is busy, is copied
    ///   (`--fork-session`), so the original keeps working undisturbed and Nook continues in the copy; an idle one that
    ///   Nook knows only from hooks continues as is.
    /// - `endingTerminal`: only when asked for explicitly: ends the original process first and continues the same
    ///   conversation here.
    /// - `choice`: another agent, account or model to continue with (see `applyChoice`); `settings`: the mode,
    ///   permissions and effort to continue with.
    @discardableResult
    func continueInNook(_ session: AgentSession, message: String? = nil, endingTerminal: Bool = false,
                        choice: AgentChoice? = nil, settings: AgentTurnSettings? = nil) async throws -> UUID {
        guard let kind = AgentKind(agentName: session.name), let provider = nookProvider(for: kind) else {
            throw NookError(tr("agents.nook.unsupported", session.name))
        }
        guard let conversation = conversationID(for: session) else { throw NookError(tr("agents.nook.noConversation")) }
        // The session open now; taking it over keeps its side panel (see `continueSession`).
        let shown = viewModel.selectedAgentID
        let busy = !session.isDetected && (session.status == .running || session.status == .waiting)
        var fork = false
        if endingTerminal {
            guard hub.processID(for: session) != nil else { throw NookError(tr("agents.nook.processUnknown", session.name)) }
            guard hub.end(session) else { throw NookError(tr("agents.nook.endFailed", session.name)) }
            // Give the agent a moment to write the last of its conversation before Nook resumes it.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        } else if busy || session.isDetected {
            // The agent still runs in its terminal. Two processes must not write one conversation: continue in a copy.
            guard provider == .claude else { throw NookError(tr("agents.nook.busyElsewhere", session.name)) }
            fork = true
        }
        let profile = self.profile(for: session) ?? profiles.profile(id: kind.rawValue) ?? .defaultProfile(kind)
        // This account's record of the conversation: a copied history can hold the same id under another account.
        let known = history.sessions.first { $0.agent == kind && $0.profileID == profile.id && $0.isConversation(conversation) }
            ?? history.sessions.first { $0.agent == kind && $0.isConversation(conversation) }
        let path = session.transcriptPath.isEmpty ? (known?.path ?? "") : session.transcriptPath
        let earlier = await earlierConversation(path: path, prompt: session.lastPrompt, reply: session.lastReply)
        // The title the conversation already has (the Claude app names every session, else its first prompt), not the
        // latest prompt; never the folder, which `adopt` replaces with the first question and a written title.
        let title = [known?.title ?? "", session.firstPrompt, session.lastPrompt].first { !$0.isEmpty } ?? ""
        let id = try await workspace.adopt(provider: provider, sessionID: conversation, profileID: profile.id,
                                           directory: session.cwd, title: title, history: earlier, fork: fork)
        try applyChoice(choice, to: id)
        applySettings(settings, to: id)
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { workspace.send(id, text: message) }
        viewModel.continueSession(as: "run:" + id.uuidString, from: shown)
        return id
    }

    /// The Nook session that already took over this earlier conversation, if any (no disk, no await), so opening it
    /// can show that session at once instead of taking it over again.
    func adoptedRun(for session: PastSession) -> UUID? {
        guard !session.sessionID.isEmpty,
              let provider = nookProvider(for: session.agent) ?? summaryProvider(for: session.agent) else { return nil }
        return workspace.takenRun(provider: provider, sessionID: session.sessionID)?.id
    }

    /// Resumes an earlier session in Nook, optionally with a first message.
    @discardableResult
    func continueInNook(_ session: PastSession, message: String? = nil, choice: AgentChoice? = nil,
                        settings: AgentTurnSettings? = nil) async throws -> UUID {
        let continues = nookProvider(for: session.agent) != nil
        guard let provider = nookProvider(for: session.agent) ?? summaryProvider(for: session.agent) else {
            throw NookError(tr("agents.nook.unsupported", session.agent.name))
        }
        let shown = viewModel.selectedAgentID
        let id: UUID
        if let taken = workspace.takenRun(provider: provider, sessionID: session.sessionID) {
            // Taken over before: open that session at once, without looking at its folder or reading its transcript again.
            workspace.reopenTaken(taken)
            id = taken.id
        } else {
            let folder = session.resumeFolder
            // Off the main thread: the folder may sit on a slow or disconnected volume.
            let folderExists = await Task.detached(priority: .userInitiated) {
                FileManager.default.fileExists(atPath: folder) || ScratchProjects.recreateIfMissing(folder)
            }.value
            guard folderExists else { throw NookError(tr("agents.nook.folderGone", folder)) }
            let profile = self.profile(for: session) ?? profiles.preferredProfile(session.agent)
            let earlier = await earlierConversation(path: session.path, prompt: session.lastPrompt, reply: session.lastReply)
            id = try await workspace.adopt(provider: provider, sessionID: session.sessionID, profileID: profile.id,
                                           directory: folder, title: session.title, history: earlier, continuesConversation: continues)
        }
        try applyChoice(choice, to: id)
        applySettings(settings, to: id)
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { workspace.send(id, text: message) }
        viewModel.continueSession(as: "run:" + id.uuidString, from: shown)
        return id
    }

    /// Moves a session Nook just took over to the agent, account or model picked in the composer: a model counts from
    /// the first turn, another agent or account starts from a summary of the conversation (see `applySelection`).
    private func applyChoice(_ choice: AgentChoice?, to id: UUID) throws {
        guard let choice else { return }
        if case .reject(let reason) = workspace.applySelection(id, provider: choice.provider, profileID: choice.profileID,
                                                               model: choice.model) {
            throw NookError(reason == "busy" ? tr("ws.error.busy") : tr("agents.switch.unavailable", choice.provider.displayName))
        }
    }

    /// Gives a session Nook just took over the mode, permissions and effort picked in the composer.
    private func applySettings(_ settings: AgentTurnSettings?, to id: UUID) {
        guard let settings, let run = workspace.run(id) else { return }
        workspace.configure(id, mode: settings.mode,
                            permission: settings.permission ?? workspace.settings.permission(for: run.provider))
        if let effort = settings.effort { workspace.setEffort(id, effort) }
    }

    /// The conversation so far, for a session Nook takes over: the whole transcript with the agent's thinking, or, when it
    /// cannot be read, the last prompt and reply.
    private func earlierConversation(path: String, prompt: String, reply: String) async -> [(kind: RunEvent.Kind, text: String)] {
        let messages = path.isEmpty ? [] : await Task.detached(priority: .userInitiated) { AgentTranscript.recent(path: path) }.value
        if !messages.isEmpty {
            // The steps and thinking without text are what happened, not what was said: the conversation goes along without them.
            return messages.compactMap { message -> (kind: RunEvent.Kind, text: String)? in
                switch message.kind {
                case .user: return (kind: .user, text: message.text)
                case .assistant: return (kind: .assistant, text: message.text)
                case .thinking: return message.text.isEmpty ? nil : (kind: .thinking, text: message.text)
                case .tools, .notice: return nil
                }
            }
        }
        var earlier: [(kind: RunEvent.Kind, text: String)] = []
        if !prompt.isEmpty { earlier.append((kind: .user, text: prompt)) }
        if !reply.isEmpty { earlier.append((kind: .assistant, text: reply)) }
        return earlier
    }

    /// Ends a running session's process (the agent saves its conversation, so it can be resumed in Nook afterwards).
    func endSession(_ session: AgentSession) throws {
        guard hub.end(session) else { throw NookError(tr("agents.nook.endFailed", session.name)) }
        history.refresh(minimumInterval: 0)
    }

    /// Starts a new session that Nook runs itself, in `folder`, with this account.
    @discardableResult
    func startInNook(_ profile: AgentProfile, folder: String, task: String, mode: ExecutionMode,
                     permission: PermissionPolicy, model: String) async throws -> UUID {
        guard let provider = nookProvider(for: profile.kind) else {
            throw NookError(tr("agents.nook.unsupported", profile.kind.name))
        }
        var config = NewRunConfig()
        config.task = task
        config.provider = provider
        config.profileID = profile.id
        config.model = model
        config.mode = mode
        config.permission = provider.capabilities.policies.contains(permission) ? permission : (provider.capabilities.policies.first ?? .acceptEdits)
        config.isolation = .folder
        config.projectPath = folder
        let id = try await workspace.start(config, allowSharedFolder: true)
        viewModel.selectedAgentID = "run:" + id.uuidString
        return id
    }

    /// Asks for a folder to start a session in.
    func chooseAgentFolder(_ kind: AgentKind) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = tr("agents.nook.chooseHere")
        panel.message = tr("agents.nook.chooseMessage", kind.name)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

/// The session that started another one from its shell (`LaunchedSessions`): an agent's test run or helper, which would
/// otherwise look like a chat you started yourself.
struct SessionLauncher: Equatable {
    var title: String
    /// The list id that opens it: "run:<uuid>" when Nook runs it or took it over, else "past:<id>"; nil when Nook does
    /// not know that session (an agent outside Nook, or one that was deleted).
    var target: String?
    /// The agent that started it: "Antigravity".
    var agent = ""

    /// Its mark in the Agents list and the header, the same arrow as the first line of the session's timeline.
    static let symbol = "arrow.turn.right.down"

    /// "Started by Antigravity in the session ‘Fix the login’": the tooltip of the list's mark and the header's link.
    var label: String {
        if agent.isEmpty { return tr("launched.by", title) }
        return title.isEmpty ? tr("ws.event.startedBy", agent) : tr("ws.event.startedByIn", agent, title)
    }
}

extension AppModel {
    /// Who launched this earlier session, if another session did.
    func launcher(of session: PastSession) -> SessionLauncher? {
        history.launcher(of: session).map(sessionLauncher)
    }

    /// Who launched the conversation a Nook session runs or took over, if another session did.
    func launcher(of run: WorkspaceRun) -> SessionLauncher? {
        // Started through Nook by another agent (`session_start`, a suggestion card): the session it worked in, by its
        // current title, else the title it had then.
        if let starter = run.starter {
            if let id = starter.parentID, let parent = workspace.run(id) {
                return SessionLauncher(title: parent.title, target: "run:" + id.uuidString, agent: starter.agent)
            }
            return SessionLauncher(title: starter.title, target: nil, agent: starter.agent)
        }
        let conversations = [run.providerSessionID].compactMap { $0 } + run.earlierConversations
        guard !conversations.isEmpty else { return nil }
        for kind in AgentKind.allCases where RunProvider(kind: kind) == run.provider {
            for conversation in conversations {
                if let parent = history.launcher(agent: kind, conversation: conversation) { return sessionLauncher(parent) }
            }
        }
        return nil
    }

    /// Who launched a session running outside Nook, if another session did.
    func launcher(of session: AgentSession) -> SessionLauncher? {
        guard let kind = AgentKind(agentName: session.name), let conversation = conversationID(for: session) else { return nil }
        return history.launcher(agent: kind, conversation: conversation).map(sessionLauncher)
    }

    private func sessionLauncher(_ parent: PastSession) -> SessionLauncher {
        if let provider = RunProvider(kind: parent.agent), let run = workspace.takenRun(provider: provider, sessionID: parent.sessionID) {
            return SessionLauncher(title: run.title, target: "run:" + run.id.uuidString, agent: parent.agent.name)
        }
        return SessionLauncher(title: AgentFormat.title(parent.title), target: "past:" + parent.id, agent: parent.agent.name)
    }
}
