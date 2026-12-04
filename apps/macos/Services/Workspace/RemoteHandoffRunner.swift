import Foundation

// Carrying out "Continue on…" (`RemoteHandoff`) away from the main actor: the worktree by git or rsync, then the agent's
// conversation. Foundation only: the tests run it against folders and repositories of their own on this computer.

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
    /// Why the git route was given up for a copy, when it was tried.
    var gitFailure: String?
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
                // A push that is refused, or a fetch that fails: the folder is copied instead, and the timeline says why.
                outcome.gitFailure = error.localizedDescription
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
            // Two folders on this computer (the tests).
            try rsyncCopy(from: job.sourceDirectory, to: folder, via: nil, skipGitFile: gitFile)
        }
    }

    private static func rsyncCopy(from source: String, to destination: String, via target: RemoteTarget?, skipGitFile: Bool) throws {
        let shell = target.map { RemoteHandoff.sshCommand(port: $0.port, identityFile: $0.identityFile, password: RemoteLaunch.password($0) != nil) }
        let output = try ProcessRunner.run(rsync, RemoteHandoff.rsyncArguments(source: source, destination: destination, shell: shell,
                                                                                skipGitFile: skipGitFile),
                                           environment: target.map { RemoteLaunch.environment(for: $0) }, timeout: 1800)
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
        let data = ConversationPaths.rebased(job.route, data: read.stdoutData, cwd: folder)
        let written = try shell(ConversationPaths.writeScript, [plan.path], on: job.targetRemote, stdin: data)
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
