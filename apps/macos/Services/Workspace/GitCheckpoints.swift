import Foundation

/// A snapshot of a session's files after a turn: a commit under a hidden ref, so the branch, HEAD
/// and the index never change.
struct RunCheckpoint: Codable, Equatable, Sendable {
    var ref: String
    var date: Date
    /// Where the agent's conversation stood then, so going back here can roll it back too.
    var conversation: ConversationMark? = nil
}

/// Whether and to which snapshot a session's files may go back. Restoring rewrites every file in the folder, so it is
/// refused whenever it would undo more than the turns you chose, or work that is not this session's.
enum RevertPlan {
    /// The most missed snapshots a session remembers: enough to refuse a wrong restore, never a growing list.
    static let missedLimit = 32

    /// The last snapshot at or before `date`, unless a turn that ended in between has no snapshot (`missed`): restoring
    /// the earlier one would also undo that turn, without saying so.
    static func checkpointIndex(_ checkpoints: [RunCheckpoint], missed: [Date], before date: Date) -> Int? {
        guard let index = checkpoints.lastIndex(where: { $0.date <= date }) else { return nil }
        let from = checkpoints[index].date
        return missed.contains { $0 > from && $0 <= date } ? nil : index
    }

    /// Two folders (normalized) where restoring one changes files of the other: the same folder, or one inside the other.
    static func overlaps(_ first: String, _ second: String) -> Bool {
        guard !first.isEmpty, !second.isEmpty else { return false }
        if first == second { return true }
        let a = first.hasSuffix("/") ? first : first + "/"
        let b = second.hasSuffix("/") ? second : second + "/"
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    /// Whether another session in an overlapping folder (`overlapping`, already checked) keeps a restore to the snapshot
    /// of `since` from running: it is at work there (files would change under it), or it finished a turn there after
    /// that snapshot (a fork, a side chat, a delegated task: the restore would throw its work away). An archived one
    /// is done with.
    static func blocks(_ other: WorkspaceRun, since: Date) -> Bool {
        guard !other.archived else { return false }
        if other.status.isActive { return true }
        let turnEnds = (other.checkpoints ?? []).map(\.date) + (other.missedCheckpoints ?? [])
        return turnEnds.contains { $0 > since }
    }
}

/// Checkpoints are made with a temporary index (`read-tree HEAD`, `add -A`, `write-tree`, `commit-tree`, `update-ref`):
/// tracked and untracked files, not ignored ones. Restoring writes the snapshot's files back and removes files that
/// were added since. Synchronous, like the rest of GitService: call off the main thread.
extension GitService {
    static func checkpointRef(session: UUID, index: Int) -> String {
        "refs/nook/checkpoints/\(session.uuidString.lowercased())/\(index)"
    }

    /// The commit and tree of `git rev-list --max-count=1 --format=%T HEAD`: "commit <oid>" and then the tree's oid.
    /// Both nil for anything else (an unborn HEAD gives no output).
    static func headAndTree(_ output: String) -> (head: String?, tree: String?) {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 2, lines[0].hasPrefix("commit "), !lines[1].isEmpty else { return (nil, nil) }
        let head = String(lines[0].dropFirst("commit ".count))
        return head.isEmpty ? (nil, nil) : (head, lines[1])
    }

    /// Captures `directory` (a repository or worktree root) under `ref`. Returns the commit.
    @discardableResult
    func checkpoint(_ directory: String, ref: String) throws -> String {
        try withTemporaryIndex(directory, seedFromCurrentIndex: true) { env in
            // HEAD and its tree from one reading of HEAD, in one process (`rev-parse HEAD HEAD^{tree}` reads HEAD twice,
            // and a commit in between would pair one commit with another's tree); both nil before the first commit.
            let (head, headTree) = Self.headAndTree((try? git(["rev-list", "--max-count=1", "--format=%T", "HEAD", "--"],
                                                              in: directory, env: env)) ?? "")
            let seeded = env["GIT_INDEX_FILE"].map { FileManager.default.fileExists(atPath: $0) } ?? false
            if !seeded, let head, !head.isEmpty { try git(["read-tree", head], in: directory, env: env) }
            if seeded { try? revealFlaggedEntries(directory, env: env) }
            do {
                try git(["add", "-A", "--", "."], in: directory, env: env)
            } catch {
                // An unmerged or unreadable index in the checkout: fall back to a fresh index from HEAD.
                guard seeded else { throw error }
                if let index = env["GIT_INDEX_FILE"] { try? FileManager.default.removeItem(atPath: index) }
                if let head, !head.isEmpty { try git(["read-tree", head], in: directory, env: env) }
                try git(["add", "-A", "--", "."], in: directory, env: env)
            }
            let tree = try git(["write-tree"], in: directory, env: env).trimmed
            let key = CheckpointReuse.key(directory: directory, remote: remote)
            // A turn that changed no file: the ref points at the same snapshot as before, without a new commit.
            if let reused = CheckpointReuse.reusable(tree: tree, head: head, headTree: headTree, last: CheckpointReuse.memo[key]),
               (try? git(["update-ref", ref, reused], in: directory, env: env)) != nil {
                return reused
            }
            var arguments = ["commit-tree", tree, "-m", Self.checkpointMessage]
            if let head, !head.isEmpty { arguments += ["-p", head] }
            let commit = try git(arguments, in: directory, env: env).trimmed
            try git(["update-ref", ref, commit], in: directory, env: env)
            CheckpointReuse.memo[key] = CheckpointReuse.Snapshot(head: head, tree: tree, commit: commit)
            return commit
        }
    }

    /// Entries the checkout's index marks assume-unchanged (`update-index --assume-unchanged`, `core.ignorestat`) or
    /// skip-worktree (a local config file kept out of commits) are skipped by `git add -A`, so a snapshot seeded from that
    /// index would miss what the agent wrote to them, and going back would put the committed version over the local one.
    /// They are entered again in the temporary index only, as plain entries without a stat cache (`--cacheinfo`), so
    /// `add -A` reads them; the checkout's own index keeps its flags. A skip-worktree file that is not on disk (outside a
    /// sparse checkout's cone) stays as it is, or the snapshot would record it as deleted; so do submodules.
    func revealFlaggedEntries(_ directory: String, env: [String: String]) throws {
        let listing = try git(["ls-files", "--stage", "-v", "-z"], in: directory, env: env)
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let entries = Self.flaggedEntries(listing) { path in
            FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
        }
        for start in stride(from: 0, to: entries.count, by: 200) {
            let batch = entries[start..<min(start + 200, entries.count)]
            let arguments = batch.flatMap { ["--cacheinfo", "\($0.mode),\($0.object),\($0.path)"] }
            try git(["-c", "core.ignorestat=false", "update-index"] + arguments, in: directory, env: env)
        }
    }

    struct FlaggedEntry: Equatable, Sendable {
        var mode: String
        var object: String
        var path: String
    }

    /// The entries of `git ls-files --stage -v -z` that `revealFlaggedEntries` enters again: a lowercase tag is
    /// assume-unchanged, `S` (or `s`) skip-worktree, which counts only for a file that `exists`. Each record reads
    /// "<tag> <mode> <object> <stage>\t<path>"; unmerged entries (stage other than 0) and submodules (160000) are left out.
    static func flaggedEntries(_ listing: String, exists: (String) -> Bool) -> [FlaggedEntry] {
        listing.split(separator: "\0").compactMap { record -> FlaggedEntry? in
            guard let tab = record.firstIndex(of: "\t"), let tag = record.first else { return nil }
            let fields = record[..<tab].split(separator: " ")
            guard fields.count == 4, fields[3] == "0", fields[1] != "160000" else { return nil }
            let path = String(record[record.index(after: tab)...])
            guard !path.isEmpty else { return nil }
            let assumed = tag.isLowercase
            let skipped = tag == "S" || tag == "s"
            guard assumed || skipped else { return nil }
            // A skip-worktree file that is not there is outside the sparse cone (or kept away on purpose): leave it.
            if skipped && !exists(path) { return nil }
            return FlaggedEntry(mode: String(fields[1]), object: String(fields[2]), path: path)
        }
    }

    /// The first snapshot of a fresh worktree: it is exactly HEAD, so the ref points there, without reading any files.
    func checkpointHead(_ directory: String, ref: String) throws {
        try git(["update-ref", ref, "HEAD"], in: directory, env: [:])
    }

    /// Puts the files of `directory` back as they were at `ref`. HEAD, the branch and the index stay as they are.
    func restore(_ directory: String, to ref: String) throws {
        let target = Set(try git(["ls-tree", "-r", "-z", "--name-only", ref], in: directory, env: [:])
            .split(separator: "\0").map(String.init))
        // What is there now (tracked and untracked, not ignored): what the snapshot does not have goes away.
        var current = try presentFiles(directory)
        try withTemporaryIndex(directory) { env in
            try git(["read-tree", ref], in: directory, env: env)
            try git(["checkout-index", "-a", "-f", "-q"], in: directory, env: env)
        }
        // The ignore rules are now the snapshot's again. When the turn added or changed a `.gitignore` (one that hides the
        // `dist/` it wrote), the files those rules hid show up now: list again and remove them too, a few times over for
        // nested ignore files. Files the snapshot's own rules ignore stay ignored, so they are never touched.
        for pass in 1...Self.restorePasses {
            let gone = current.subtracting(target).filter { !$0.split(separator: "/").contains("..") && !$0.hasPrefix("/") }.sorted()
            if !gone.isEmpty { removeFiles(gone, in: directory) }
            guard pass < Self.restorePasses else { return }
            let now = try presentFiles(directory)
            if now.subtracting(target).isEmpty { return }
            current = now
        }
    }

    /// How many times `restore` removes what the snapshot does not have (see there).
    static let restorePasses = 4

    /// Tracked and untracked files of `directory`, without the ignored ones.
    private func presentFiles(_ directory: String) throws -> Set<String> {
        try withTemporaryIndex(directory, seedFromCurrentIndex: true) { env -> Set<String> in
            try git(["add", "-A", "--", "."], in: directory, env: env)
            return Set(try git(["ls-files", "-z"], in: directory, env: env).split(separator: "\0").map(String.init))
        }
    }

    private func removeFiles(_ gone: [String], in directory: String) {
        if let remote {
            // On the other machine: the same files removed there, a batch at a time.
            for start in stride(from: 0, to: gone.count, by: 200) {
                let batch = Array(gone[start..<min(start + 200, gone.count)])
                _ = try? ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.run("rm", ["-f", "--"] + batch, target: remote, directory: directory),
                                           environment: RemoteLaunch.environment(for: remote), timeout: 120)
            }
            return
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        for path in gone {
            let url = root.appendingPathComponent(path).standardizedFileURL
            guard url.path.hasPrefix(root.path + "/") else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes the given checkpoint refs (the ones past a point you went back to).
    func removeCheckpointRefs(_ directory: String, refs: [String]) {
        for ref in refs where ref.hasPrefix("refs/nook/checkpoints/") { _ = try? git(["update-ref", "-d", ref], in: directory, env: [:]) }
        CheckpointReuse.forget(directory: directory, remote: remote)
    }

    /// Removes a session's checkpoints (when the session is deleted).
    func removeCheckpoints(_ directory: String, session: UUID) {
        let prefix = "refs/nook/checkpoints/\(session.uuidString.lowercased())/"
        CheckpointReuse.forget(directory: directory, remote: remote)
        guard let list = try? git(["for-each-ref", "--format=%(refname)", prefix], in: directory, env: [:]) else { return }
        for ref in list.split(separator: "\n") { _ = try? git(["update-ref", "-d", String(ref)], in: directory, env: [:]) }
    }

    // MARK: Helpers

    func withTemporaryIndex<T>(_ directory: String, seedFromCurrentIndex: Bool = false, _ body: ([String: String]) throws -> T) throws -> T {
        if let remote {
            // The index lives where git runs: on the other machine.
            let index = "/tmp/nook-index-\(UUID().uuidString)"
            defer {
                _ = try? ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.run("rm", ["-f", "--", index], target: remote, directory: nil),
                                           environment: RemoteLaunch.environment(for: remote), timeout: 30)
            }
            return try body(["GIT_INDEX_FILE": index])
        }
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("nook-index-\(UUID().uuidString)").path
        if seedFromCurrentIndex,
           let current = (try? run(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: directory))?.trimmed,
           !current.isEmpty, FileManager.default.fileExists(atPath: current) {
            // Seeding with the checkout's index keeps Git's stat cache intact, so `git add -A` does not re-hash every file.
            try? FileManager.default.copyItem(atPath: current, toPath: index)
        }
        defer { try? FileManager.default.removeItem(atPath: index) }
        return try body(["GIT_INDEX_FILE": index])
    }

    /// git with extra environment; a commit identity so `commit-tree` works without a configured user.
    @discardableResult
    func git(_ arguments: [String], in directory: String, env extra: [String: String]) throws -> String {
        var env = environment
        for (key, value) in ["GIT_AUTHOR_NAME": "Nook", "GIT_AUTHOR_EMAIL": "nook@localhost",
                             "GIT_COMMITTER_NAME": "Nook", "GIT_COMMITTER_EMAIL": "nook@localhost"] { env[key] = value }
        for (key, value) in extra { env[key] = value }
        let output: ProcessRunner.Output
        if let remote {
            var variables = extra
            for key in ["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"] { variables[key] = env[key] }
            output = try ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.git(["-C", directory] + arguments, target: remote, directory: directory,
                                                                               environment: variables),
                                           environment: RemoteLaunch.environment(for: remote), timeout: 120)
        } else {
            output = try ProcessRunner.run(executable, ["-C", directory] + arguments, in: directory, environment: env, timeout: 120)
        }
        guard output.status == 0, !output.timedOut else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitError(message.isEmpty ? "git \(arguments.first ?? "") failed (\(output.status))." : message)
        }
        return output.stdout
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
