import Foundation

// "Continue on…": a session moves to this Mac or another machine and goes on there (`RemoteHandoff`). The old session
// ends with a line that leads to the new one; the new one starts with the old timeline, a line back, and either the
// agent's own conversation (copied to where its CLI looks) or the summary a switch hands over.

/// Sessions that are being moved right now: their menus offer nothing until it is done.
@MainActor private var handoffsUnderway: Set<UUID> = []

extension WorkspaceManager {
    /// The places this session can continue on: this Mac and your machines, without the one it is on.
    func continueTargets(for id: UUID) -> [HandoffPlace] {
        guard let run = run(id), !run.archived else { return [] }
        return HandoffPlace.targets(from: .of(run), machines: RemoteMachines.load(),
                                    unlocked: { RemotePasswords.shared.isUnlocked($0) })
    }

    /// Whether the session can move now: not while its agent works or it is being moved already.
    func canContinueElsewhere(_ id: UUID) -> Bool {
        guard let run = run(id), run.status != .preparing else { return false }
        return canTransfer(id) && !handoffsUnderway.contains(id)
    }

    /// "This Mac", or the machine's name.
    func placeName(_ place: HandoffPlace) -> String {
        guard let machineID = place.machineID else { return tr("ws.remote.thisMac") }
        return RemoteMachines.load().first { $0.id == machineID }?.name ?? machineID
    }

    /// Whether the agent resumes its own conversation on the new place, rather than a summary.
    func continuesConversation(_ id: UUID) -> Bool {
        guard let run = run(id) else { return false }
        return run.provider.capabilities.conversationImport != .none && run.providerSessionID != nil && !forkNext.contains(id)
    }

    /// Moves the session to `place` (asked and confirmed by the caller). Returns the new session, or nil when it could
    /// not move (the reason is in the old session's timeline).
    @discardableResult
    func continueOn(_ id: UUID, to place: HandoffPlace) async -> UUID? {
        guard canContinueElsewhere(id), let run = run(id), place != HandoffPlace.of(run) else { return nil }
        let machines = RemoteMachines.load()
        let targetMachine = place.machineID.flatMap { machineID in machines.first { $0.id == machineID } }
        guard place == .thisMac || targetMachine != nil, let localGit = gitService, let sourceGit = sessionGit(for: run) else { return nil }
        let sourceMachine = run.remote.flatMap { remote in machines.first { $0.id == remote.machineID } }
        let project = RemoteHandoff.localProject(of: run, machine: sourceMachine)
        let targetRepo: String? = {
            guard let project else { return nil }
            guard let targetMachine else { return FileManager.default.fileExists(atPath: project) ? project : nil }
            return targetMachine.folder(for: project)
        }()
        let targetRemote = targetMachine.map { RemoteTarget(machine: $0, directory: "~") }
        let route = run.provider.capabilities.conversationImport
        let name = placeName(place)
        let branchSlug = WorktreeNaming.directorySlug(branch: run.branch ?? RemoteHandoff.branchName(nil, existsThere: false, session: id))
        let job = HandoffJob(
            session: id, sourceDirectory: run.workingDirectory, sourceRoot: run.repoRoot ?? run.projectPath,
            sourceRemote: run.remote, sourceGit: sourceGit, targetRemote: targetRemote,
            targetGit: targetRemote.map { GitService(executable: "git", remote: $0) } ?? localGit, targetRepo: targetRepo,
            branch: run.branch, worktreeRootHere: settings.worktreeRoot, reserved: Set(runs.compactMap(\.worktreePath)),
            repoName: ((targetRepo ?? run.repoRoot ?? run.projectPath) as NSString).lastPathComponent, slug: branchSlug,
            route: continuesConversation(id) ? route : .none, providerSession: run.providerSessionID,
            localAgentHome: localConversationHome(route, profileID: run.profileID))

        handoffsUnderway.insert(id)
        defer { handoffsUnderway.remove(id) }
        append(id, RunEvent(kind: .system, text: tr("ws.continueOn.moving", name), tool: "moving"))
        // The agent lets go of its conversation first, so the copy is the whole of it.
        closeCodexServer(id)
        closeClaudeProcess(id)
        closeAcpClient(id)
        closeOpenCodeSession(id)

        let outcome: HandoffOutcome
        do {
            outcome = try await Task.detached(priority: .userInitiated) { try HandoffRunner.perform(job) }.value
        } catch {
            append(id, RunEvent(kind: .error, text: tr("ws.continueOn.failed", error.localizedDescription)))
            return nil
        }
        guard let source = self.run(id) else { return nil }
        loadTimeline(id)
        let events = timeline(id)
        let newID = UUID()
        var copy = branchCopy(of: source, id: newID, title: source.title,
                              lineage: RunLineage(kind: .fork, parentID: id, atEvent: events.count))
        copy.lineage = nil
        copy.isolation = .worktree
        copy.worktreePath = outcome.folder
        copy.workingDirectory = outcome.folder
        copy.repoRoot = outcome.repoRoot
        copy.projectPath = targetRemote == nil ? (project ?? outcome.repoRoot ?? outcome.folder) : (outcome.repoRoot ?? outcome.folder)
        copy.branch = outcome.branch
        copy.baseBranch = source.baseBranch
        copy.remote = targetRemote.map { var target = $0; target.directory = outcome.folder; return target }
        copy.providerSessionID = outcome.session
        copy.goal = outcome.session == nil ? nil : source.goal
        var handoff: ContextHandoff.Rendered?
        if outcome.session == nil {
            handoff = ContextHandoff.render(events: events, source: source.provider.displayName,
                                            session: bridge(for: id) == nil ? nil : id)
            copy.pendingHandoff = handoff?.text
            copy.mainThreadTold = nil
            copy.extraProjectsTold = nil
        }
        runs.insert(copy, at: 0)
        self.events[newID] = events
        let from = placeName(HandoffPlace.of(source))
        append(newID, RunEvent(kind: .system, text: tr("ws.continueOn.movedFrom", source.title, from), tool: "moved",
                               output: id.uuidString))
        append(newID, RunEvent(kind: .system, text: tr(outcome.transfer == .git ? "ws.continueOn.viaGit" : "ws.continueOn.viaCopy"),
                               detail: outcome.gitFailure))
        if outcome.session != nil {
            append(newID, RunEvent(kind: .system, text: tr("ws.continueOn.resumed", source.provider.displayName)))
        } else if let handoff {
            appendHandoffNote(newID, handoff)
        }
        append(id, RunEvent(kind: .system, text: tr("ws.continueOn.movedTo", name), tool: "moved", output: newID.uuidString))
        selectedRunID = newID
        if let targetRemote {
            RemoteMachines.markUsed(id: targetRemote.machineID)
            Task { await prepareRemoteBridge(targetRemote) }
        }
        refreshGit(newID)
        scheduleSave()
        return newID
    }

    /// The agent's own folder on this Mac for the session's account: where its conversations are.
    private func localConversationHome(_ route: ConversationImportRoute, profileID: String) -> String {
        let account = accountEnvironment(profileID)
        switch route {
        case .claudeProjects: return account["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? AgentKind.claude.defaultHome.path
        case .codexRollouts: return account["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? AgentKind.codex.defaultHome.path
        case .piSessions: return AgentKind.pi.defaultHome.path
        case .none: return ""
        }
    }
}
