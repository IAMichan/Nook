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
        append(newID, RunEvent(kind: .system, text: tr(outcome.transfer == .git ? "ws.continueOn.viaGit" : "ws.continueOn.viaCopy")))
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

/// Everything a move needs, read on the main actor and carried out away from it.
struct HandoffJob: Sendable {
    var session: UUID
    var sourceDirectory: String
    var sourceRoot: String
    var sourceRemote: RemoteTarget?
    var sourceGit: GitService
    var targetRemote: RemoteTarget?
    var targetGit: GitService
    /// The project's checkout on the new place, when it has one.
    var targetRepo: String?
    var branch: String?
    var worktreeRootHere: String
    var reserved: Set<String>
    var repoName: String
    var slug: String
    var route: ConversationImportRoute
    var providerSession: String?
    var localAgentHome: String
}

struct HandoffOutcome: Sendable {
    var folder: String
    var repoRoot: String?
    var branch: String?
    var transfer: WorktreeTransfer
    /// The conversation the agent resumes there; nil starts from a summary.
    var session: String?
}

/// Carries a move out: synchronous, off the main thread.
enum HandoffRunner {
    static let rsync = "/usr/bin/rsync"

    static func perform(_ job: HandoffJob) throws -> HandoffOutcome {
        let sourceHome = try job.sourceRemote.map(home) ?? NSHomeDirectory()
        let targetHome = try job.targetRemote.map(home) ?? NSHomeDirectory()
        let root = job.targetRemote == nil ? (job.worktreeRootHere as NSString).expandingTildeInPath : RemoteShell.worktreeRoot(home: targetHome)
        let folder = WorktreeNaming.worktreePath(root: root, repoName: job.repoName, slug: job.slug) { path in
            job.reserved.contains(path) || (job.targetRemote.map { RemoteShell.exists(path, on: $0) } ?? FileManager.default.fileExists(atPath: path))
        }
        var outcome = HandoffOutcome(folder: folder, repoRoot: nil, branch: job.branch, transfer: .copy, session: nil)
        if let repo = job.targetRepo,
           RemoteHandoff.transfer(sourceRemote: job.sourceGit.remoteURL(job.sourceRoot), targetRemote: job.targetGit.remoteURL(repo)) == .git {
            do {
                outcome.branch = try moveWithGit(job, repo: repo, folder: folder)
                outcome.transfer = .git
                outcome.repoRoot = repo
            } catch {
                // A push that is refused, or a fetch that fails: the folder is copied instead.
                Log.agents.notice("Continue on: git route failed, copying instead: \(error.localizedDescription, privacy: .public)")
            }
        }
        if outcome.transfer == .copy {
            try copyFolder(job, to: folder)
            outcome.repoRoot = job.targetGit.repositoryRoot(for: folder)
            outcome.branch = outcome.repoRoot.flatMap { job.targetGit.currentBranch($0) }
        }
        if job.route != .none {
            outcome.session = try? importConversation(job, folder: folder, sourceHome: sourceHome, targetHome: targetHome)
        }
        return outcome
    }

    private static func home(_ target: RemoteTarget) throws -> String {
        guard let home = RemoteShell.home(target) else { throw GitError(tr("ws.continueOn.noHome", target.name)) }
        return home
    }

    /// The work in progress as a snapshot commit, pushed to a temporary branch, fetched there into a new worktree on the
    /// session's branch, with the snapshot's changes uncommitted again. The temporary branch and refs are removed on both
    /// sides. Returns the branch it continues on.
    private static func moveWithGit(_ job: HandoffJob, repo: String, folder: String) throws -> String {
        let ref = RemoteHandoff.handoffRef(job.session)
        let travel = RemoteHandoff.handoffBranch(job.session)
        let commit = try job.sourceGit.checkpoint(job.sourceDirectory, ref: ref)
        defer { _ = try? job.sourceGit.run(["update-ref", "-d", ref], in: job.sourceDirectory) }
        try job.sourceGit.run(["push", "--no-verify", "--quiet", "origin", "\(commit):refs/heads/\(travel)"], in: job.sourceDirectory, timeout: 300)
        defer { _ = try? job.targetGit.run(["push", "--no-verify", "--quiet", "origin", "--delete", travel], in: repo, timeout: 60) }
        try job.targetGit.run(["fetch", "--no-tags", "--quiet", "origin", "+refs/heads/\(travel):\(ref)"], in: repo, timeout: 300)
        defer { _ = try? job.targetGit.run(["update-ref", "-d", ref], in: repo) }
        let taken = job.branch.map { (try? job.targetGit.run(["rev-parse", "--verify", "--quiet", "refs/heads/" + $0], in: repo)) != nil } ?? false
        let branch = RemoteHandoff.branchName(job.branch, existsThere: taken, session: job.session)
        try job.targetGit.run(["worktree", "add", "-b", branch, folder, commit], in: repo, timeout: 300)
        // The snapshot's own changes go back to being changes, on top of the commit the session had.
        if let parent = (try? job.targetGit.run(["rev-parse", "--verify", "--quiet", commit + "^"], in: folder))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
            try job.targetGit.run(["reset", "--mixed", "--quiet", parent], in: folder)
        }
        return branch
    }

    /// The session's folder copied with rsync; between two machines through a folder here.
    private static func copyFolder(_ job: HandoffJob, to folder: String) throws {
        let gitFile = isFile(job.sourceDirectory + "/.git", on: job.sourceRemote)
        try makeFolder(folder, on: job.targetRemote)
        switch (job.sourceRemote, job.targetRemote) {
        case (nil, let target?):
            try rsyncCopy(from: job.sourceDirectory, to: RemoteHandoff.rsyncRemote(host: target.host, path: folder), via: target, skipGitFile: gitFile)
        case (let source?, nil):
            try rsyncCopy(from: RemoteHandoff.rsyncRemote(host: source.host, path: job.sourceDirectory), to: folder, via: source, skipGitFile: gitFile)
        case (let source?, let target?):
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("nook-handoff-" + job.session.uuidString).path
            try makeFolder(staging, on: nil)
            defer { try? FileManager.default.removeItem(atPath: staging) }
            try rsyncCopy(from: RemoteHandoff.rsyncRemote(host: source.host, path: job.sourceDirectory), to: staging, via: source, skipGitFile: gitFile)
            try rsyncCopy(from: staging, to: RemoteHandoff.rsyncRemote(host: target.host, path: folder), via: target, skipGitFile: false)
        case (nil, nil):
            throw GitError(tr("ws.continueOn.samePlace"))
        }
    }

    private static func rsyncCopy(from source: String, to destination: String, via target: RemoteTarget, skipGitFile: Bool) throws {
        let password = RemoteLaunch.password(target)
        let shell = RemoteHandoff.sshCommand(port: target.port, identityFile: target.identityFile, password: password != nil)
        let output = try ProcessRunner.run(rsync, RemoteHandoff.rsyncArguments(source: source, destination: destination, shell: shell,
                                                                                skipGitFile: skipGitFile),
                                           environment: RemoteLaunch.environment(for: target), timeout: 1800)
        guard output.status == 0, !output.timedOut else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitError(tr("ws.continueOn.copyFailed", message.isEmpty ? String(output.status) : String(message.prefix(300))))
        }
    }

    /// Finds the agent's conversation on the old place, reads it, and writes it where the agent looks on the new one.
    /// Returns the session the agent resumes there.
    private static func importConversation(_ job: HandoffJob, folder: String, sourceHome: String, targetHome: String) throws -> String? {
        guard let script = ConversationPaths.findScript(job.route), let session = job.providerSession else { return nil }
        let sourceAgentHome = job.sourceRemote == nil ? job.localAgentHome : ConversationPaths.agentHome(job.route, home: sourceHome)
        let targetAgentHome = job.targetRemote == nil ? job.localAgentHome : ConversationPaths.agentHome(job.route, home: targetHome)
        guard let sourceAgentHome, let targetAgentHome else { return nil }
        let found = try shell(script, ConversationPaths.findArguments(job.route, agentHome: sourceAgentHome, session: session,
                                                                      cwd: job.sourceDirectory), on: job.sourceRemote)
            .stdout.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard !found.isEmpty, let plan = ConversationPaths.target(job.route, agentHome: targetAgentHome, cwd: folder,
                                                                  session: session, sourceFile: found) else { return nil }
        let read = try shell(#"cat "$1""#, [found], on: job.sourceRemote)
        guard read.status == 0, !read.stdoutData.isEmpty else { return nil }
        let written = try shell(ConversationPaths.writeScript, [plan.path], on: job.targetRemote, stdin: read.stdoutData)
        return written.status == 0 ? plan.session : nil
    }

    /// `sh -c <script> sh <arguments…>` here, or on a machine over its shared connection.
    private static func shell(_ script: String, _ arguments: [String], on target: RemoteTarget?, stdin: Data? = nil) throws -> ProcessRunner.Output {
        guard let target else {
            return try ProcessRunner.run("/bin/sh", ["-c", script, "sh"] + arguments, stdin: stdin, timeout: 300)
        }
        return try ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.run("sh", ["-c", script, "sh"] + arguments, target: target, directory: nil),
                                     environment: RemoteLaunch.environment(for: target), stdin: stdin, timeout: 300)
    }

    private static func isFile(_ path: String, on target: RemoteTarget?) -> Bool {
        guard let target else {
            var folder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && !folder.boolValue
        }
        return (try? shell(#"[ -f "$1" ]"#, [path], on: target))?.status == 0
    }

    private static func makeFolder(_ path: String, on target: RemoteTarget?) throws {
        guard let target else {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return
        }
        guard try shell(#"mkdir -p "$1""#, [path], on: target).status == 0 else {
            throw GitError(tr("ws.continueOn.copyFailed", path))
        }
    }
}
