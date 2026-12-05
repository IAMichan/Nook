import Foundation

/// How often the Git state of a shown folder is read. Each read starts three or four Git processes, about ten when the
/// branch list is due, so a session left open all day should not keep asking at the rate a working agent needs.
enum FolderGitPace {
    /// Seconds to the next read: quick while an agent changes the folder, slower for what only you change, slowest for a
    /// folder that is no repository. Stretched by the energy plan (`EnergyPlan.slowdown`).
    static func interval(agentWorking: Bool, isRepository: Bool, slowdown: Double) -> TimeInterval {
        let base: TimeInterval = !isRepository ? 60 : (agentWorking ? 8 : 20)
        return base * max(1, slowdown)
    }
}

struct GitError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Kind of file change as reported by Git.
enum GitChangeKind: String, Codable, Sendable {
    case added, modified, deleted, renamed, copied, untracked, conflicted, typeChanged

    var letter: String {
        switch self {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .untracked: return "U"
        case .conflicted: return "!"
        case .typeChanged: return "T"
        }
    }
}

struct GitFileChange: Equatable, Identifiable, Sendable {
    var path: String
    var oldPath: String?
    var kind: GitChangeKind
    var staged: Bool
    var unstaged: Bool
    var added: Int?
    var removed: Int?

    var id: String { path }
}

/// One commit in the diff panel's list of commits.
struct GitCommitSummary: Equatable, Identifiable, Sendable {
    /// The full hash.
    let id: String
    /// The first parent; nil for the first commit of a repository.
    var parent: String?
    var subject: String
    var author: String
    var date: Date?

    var shortID: String { String(id.prefix(7)) }
}

struct GitStatus: Equatable, Sendable {
    var branch: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    var detached = false
    var files: [GitFileChange] = []

    var isClean: Bool { files.isEmpty }
}

struct GitWorktree: Equatable, Identifiable, Sendable {
    var path: String
    var head: String
    var branch: String?
    var isMain: Bool
    var locked: Bool
    var prunable: Bool
    var id: String { path }
}

/// All Git operations used by Nook. Every function is synchronous: call from off the main thread.
/// Arguments pass as a list to Git, so branch names or paths can never execute as shell commands.
struct GitService: Sendable {
    let executable: String
    /// Set for a session on another machine: every git command runs there, over ssh (see RemoteLaunch.git).
    var remote: RemoteTarget? = nil

    /// Result of `locate()`, resolved once per launch: spawning `git --version` on every call is slow and must never
    /// happen on the main thread (e.g. each time a view creates its model).
    static let shared: GitService? = locate()

    /// Locates Git. Nil if unavailable (on macOS: without Command Line Tools, /usr/bin/git does not work).
    static func locate(fileManager: FileManager = .default) -> GitService? {
        for path in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"] where fileManager.isExecutableFile(atPath: path) {
            let service = GitService(executable: path)
            if let output = try? service.raw(["--version"], in: nil, timeout: 15), output.status == 0,
               output.stdout.hasPrefix("git version") {
                return service
            }
        }
        return nil
    }

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        // Never block on password prompt; credential helper (Keychain) continues to work.
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["LC_ALL"] = "C"
        return env
    }

    func raw(_ arguments: [String], in directory: String?, timeout: TimeInterval = 60) throws -> ProcessRunner.Output {
        if let remote {
            return try ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.git(arguments, target: remote, directory: directory),
                                         environment: RemoteLaunch.environment(for: remote), timeout: timeout)
        }
        return try ProcessRunner.run(executable, arguments, in: directory, environment: environment, timeout: timeout)
    }

    /// Runs git and throws an error with Git's error output on failure.
    @discardableResult
    func run(_ arguments: [String], in directory: String, timeout: TimeInterval = 60, okStatuses: Set<Int32> = [0]) throws -> String {
        let output = try raw(["-C", directory] + arguments, in: directory, timeout: timeout)
        if output.timedOut { throw GitError("git \(arguments.first ?? "") timed out and was stopped.") }
        guard okStatuses.contains(output.status) else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitError(message.isEmpty ? "git \(arguments.first ?? "") failed (\(output.status))." : message)
        }
        return output.stdout
    }

    // MARK: Repository

    /// Root of repository containing `path`, or nil if not a repository.
    func repositoryRoot(for path: String) -> String? {
        guard let text = try? run(["rev-parse", "--show-toplevel"], in: path) else { return nil }
        let root = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : root
    }

    /// Shared .git directory: identical across root workspace and all its worktrees.
    func commonDirectory(for path: String) -> String? {
        guard let text = try? run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: path) else { return nil }
        let dir = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nil : dir
    }

    func hasCommits(_ repo: String) -> Bool {
        (try? run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: repo)) != nil
    }

    func currentBranch(_ repo: String) -> String? {
        guard let text = try? run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: repo) else { return nil }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Local branches and remote branches (excluding origin/HEAD).
    func branches(_ repo: String) throws -> (local: [String], remote: [String]) {
        let text = try run(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes"], in: repo)
        var local: [String] = []
        var remote: [String] = []
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("refs/heads/") {
                local.append(String(line.dropFirst("refs/heads/".count)))
            } else if line.hasPrefix("refs/remotes/"), !line.hasSuffix("/HEAD") {
                remote.append(String(line.dropFirst("refs/remotes/".count)))
            }
        }
        return (local, remote)
    }

    /// Default remote base branch (origin/main), otherwise current branch.
    func defaultBaseBranch(_ repo: String, localBranches: [String]? = nil, fallbackBranch: String? = nil) -> String? {
        if let text = try? run(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], in: repo) {
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                let short = name.hasPrefix("origin/") ? String(name.dropFirst(7)) : name
                let locals = localBranches ?? (try? branches(repo).local) ?? []
                if locals.contains(short) { return short }
                return name
            }
        }
        return fallbackBranch ?? currentBranch(repo)
    }

    /// Where a new worktree starts: the remote's default branch (`origin/main`), so a session begins from what is on the
    /// server, not from a local copy that may be behind or carry unpushed commits. Without a remote, `defaultBaseBranch`.
    func worktreeBaseBranch(_ repo: String, localBranches: [String]? = nil, fallbackBranch: String? = nil) -> String? {
        let remotes = remotes(repo)
        if let remote = remotes.contains("origin") ? "origin" : remotes.first,
           let name = defaultBranch(repo, remote: remote), refExists("refs/remotes/\(remote)/\(name)", in: repo) {
            return "\(remote)/\(name)"
        }
        return defaultBaseBranch(repo, localBranches: localBranches, fallbackBranch: fallbackBranch)
    }

    /// Brings a remote-tracking base (`origin/main`) up to date right before a worktree starts from it. Best effort:
    /// offline or without access, the worktree starts from the last fetched state. Local bases are left alone. A session
    /// that waits for the fetch passes a short `timeout`, so a slow network never holds its start for long.
    @discardableResult
    func refreshRemoteBase(_ base: String, in repo: String, timeout: TimeInterval = 20) -> RemoteBaseRefresh {
        guard let slash = base.firstIndex(of: "/") else { return .local }
        let remote = String(base[..<slash])
        let branch = String(base[base.index(after: slash)...])
        guard !branch.isEmpty, remotes(repo).contains(remote), refExists("refs/remotes/\(base)", in: repo) else { return .local }
        do {
            _ = try run(["fetch", "--quiet", "--no-tags", remote, "+refs/heads/\(branch):refs/remotes/\(base)"], in: repo, timeout: timeout)
            return .fetched
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func refExists(_ ref: String, in repo: String) -> Bool {
        (try? run(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], in: repo)) != nil
    }

    func localBranchExists(_ name: String, in repo: String) -> Bool {
        (try? run(["show-ref", "--verify", "--quiet", "refs/heads/" + name], in: repo)) != nil
    }

    /// Renames a local branch that was never pushed (it has no upstream), also while a worktree has it checked out.
    func renameUnpublishedBranch(_ old: String, to new: String, in repo: String) throws {
        guard localBranchExists(old, in: repo) else { throw GitError("Branch '\(old)' does not exist.") }
        guard (try? run(["rev-parse", "--abbrev-ref", "--verify", "--quiet", old + "@{upstream}"], in: repo)) == nil else {
            throw GitError("Branch '\(old)' is already published.")
        }
        guard isValidBranchName(new, in: repo), !localBranchExists(new, in: repo) else {
            throw GitError("'\(new)' is not a free branch name.")
        }
        try run(["branch", "-m", old, new], in: repo)
    }

    /// Asks Git whether this is a valid branch name.
    func isValidBranchName(_ name: String, in repo: String) -> Bool {
        guard WorktreeNaming.isPlausibleBranchName(name) else { return false }
        return (try? run(["check-ref-format", "--branch", name], in: repo)) != nil
    }

    func remotes(_ repo: String) -> [String] {
        ((try? run(["remote"], in: repo)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Kept per folder while its git config files stay the same (`RemoteURLCache`): the forge of a folder is asked for by
    /// many panels and every pull request round, and it hardly ever changes. Only a found URL is kept.
    func remoteURL(_ repo: String, remote: String = "origin") -> String? {
        let key = RemoteURLCache.key(directory: repo, remote: remote)
        let system = self.remote == nil ? systemConfigFiles() : nil
        let signature = self.remote == nil ? RemoteURLCache.signature(for: repo, system: system) : nil
        if let signature, let known = RemoteURLCache.memo[key], known.signature == signature { return known.url }
        let text = (try? run(["remote", "get-url", remote], in: repo))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (text?.isEmpty ?? true) ? nil : text
        if let signature, let url, let system, let files = RemoteURLCache.configFiles(for: repo, system: system),
           !RemoteURLCache.includesOtherFiles(files) {
            RemoteURLCache.memo[key] = RemoteURLCache.Entry(signature: signature, url: url)
        } else {
            RemoteURLCache.memo[key] = nil
        }
        return url
    }

    /// The system config files this git reads, asked of it once per executable: a git outside /usr/bin reads
    /// `$(prefix)/etc/gitconfig`, not /etc/gitconfig. Nil when it does not say, and then no remote URL is kept.
    func systemConfigFiles() -> [String]? {
        if let known = RemoteURLCache.systemMemo[executable] { return known.files }
        let system = try? ProcessRunner.run(executable, ["config", "--system", "--show-origin", "--list"], in: "/",
                                            environment: environment, timeout: 15)
        let scoped = try? ProcessRunner.run(executable, ["config", "--show-origin", "--show-scope", "--list"], in: "/",
                                            environment: environment, timeout: 15)
        let files = system.flatMap { RemoteURLCache.systemFiles(system: $0.stdout + "\n" + $0.stderr, scoped: scoped?.stdout ?? "") }
        RemoteURLCache.systemMemo[executable] = RemoteURLCache.SystemFiles(files: files)
        return files
    }

    // MARK: Status and changes

    /// Fast count of dirty/untracked files without running `git diff --numstat` or reading untracked file contents.
    func changedFileCount(_ directory: String) -> Int? {
        guard let text = try? run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: directory) else { return nil }
        return Self.parseStatus(text).files.count
    }

    /// Local files that keep a worktree from being cleaned up, as `keepWhen` counts them (`WorktreeCleanup.KeepWhen`).
    func localChangeCount(_ directory: String, keepWhen: WorktreeCleanup.KeepWhen) -> Int? {
        switch keepWhen {
        case .uncommittedChanges:
            return changedFileCount(directory)
        case .editedTrackedFiles:
            guard let text = try? run(["status", "--porcelain=v1", "-z", "--untracked-files=no"], in: directory) else { return nil }
            return Self.parseStatus(text).files.count
        case .anyLocalFiles:
            // Ignored files count too (one entry per ignored folder), but not `node_modules`, which a setup makes again.
            guard let text = try? run(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored=traditional"],
                                      in: directory) else { return nil }
            return Self.parseStatus(text).files.count(where: { !$0.path.split(separator: "/").contains("node_modules") })
        }
    }

    /// Commits on HEAD that no remote branch has: work a merged pull request does not cover. Nil when git cannot tell.
    func unpushedCommitCount(_ directory: String) -> Int? {
        guard let text = try? run(["rev-list", "--count", "HEAD", "--not", "--remotes"], in: directory) else { return nil }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func remoteBranchExists(_ name: String, in repo: String, remote: String = "origin") -> Bool {
        (try? run(["show-ref", "--verify", "--quiet", "refs/remotes/\(remote)/" + name], in: repo)) != nil
    }

    /// The subjects of the latest commits on the current branch, newest first (for `CommitStyle.repository`).
    func recentSubjects(_ directory: String, count: Int = 20) -> [String] {
        guard let text = try? run(["log", "-n", String(count), "--no-merges", "--format=%s"], in: directory, timeout: 10) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func status(_ directory: String) throws -> GitStatus {
        let text = try run(["status", "--porcelain=v1", "-z", "--branch", "--untracked-files=all"], in: directory)
        var status = Self.parseStatus(text)
        guard !status.files.isEmpty else { return status }
        // Lines added/removed: from diff for tracked files, from the file itself for untracked.
        if let numstat = try? run(["diff", "--numstat", "-z", "HEAD"], in: directory) {
            let counts = Self.parseNumstat(numstat)
            for index in status.files.indices {
                if let count = counts[status.files[index].path] {
                    status.files[index].added = count.added
                    status.files[index].removed = count.removed
                } else if status.files[index].kind == .untracked {
                    status.files[index].added = Self.lineCount(of: URL(fileURLWithPath: directory).appendingPathComponent(status.files[index].path).path)
                    status.files[index].removed = 0
                }
            }
        }
        return status
    }

    /// The commits the working tree builds on: HEAD, plus what is being merged in while a merge is under way.
    /// Empty before the first commit.
    func headCommits(_ directory: String) -> [String] {
        // `--revs-only` drops a `MERGE_HEAD` that does not exist instead of failing, so this stays one process.
        let text = try? run(["rev-parse", "--revs-only", "HEAD", "MERGE_HEAD"], in: directory)
        return text?.split(whereSeparator: \.isNewline).map(String.init) ?? []
    }

    /// Where the branch split off `base`; nil when they share no history or `base` does not exist. During a merge the
    /// working tree already holds what comes in, so that counts as part of the branch, as it will once committed.
    /// Otherwise everything `base` did since the old split point would read as the branch's own work.
    func mergeBase(_ directory: String, base: String) -> String? {
        mergeBase(directory, base: base, commits: headCommits(directory))
    }

    private func mergeBase(_ directory: String, base: String, commits: [String]) -> String? {
        guard !commits.isEmpty else { return nil }
        let text = (try? run(["merge-base", base] + commits, in: directory))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty ?? true) ? nil : text
    }

    /// Where the branch's own work starts, also once it is merged. A merge commit makes the branch's tip part of `base`,
    /// so `mergeBase` is that tip and the work seems gone; then this is where the branch left `base` before that merge.
    /// A branch with no work of its own (the tip is a plain commit of `base`) stays at its tip.
    ///
    /// The answer depends only on the commits HEAD (and MERGE_HEAD) and `base` point at, so it is kept per those object
    /// ids (`BranchPointCache`): asked again before a ref moves, it costs two quick `rev-parse`s instead of the merge-base
    /// walks. Not in a shallow repository: git takes its boundary commits for roots, so fetching more history can move
    /// the answer for the same commits.
    func branchPoint(_ directory: String, base: String) -> String? {
        let commits = headCommits(directory)
        guard !commits.isEmpty,
              let resolved = try? run(["rev-parse", "--is-shallow-repository", "--verify", "--quiet", base + "^{commit}"], in: directory),
              let (target, shallow) = BranchPointCache.parseBase(resolved)
        else { return nil }
        let key = BranchPointCache.key(base: target, heads: commits)
        if !shallow, let known = BranchPointCache.memo[key] { return known.point }
        let (point, complete) = branchPoint(directory, base: target, commits: commits)
        // "No shared history" is not kept either: more history can find one for the same commits. Nor is a stand-in
        // from a lookup that failed: once git answers again, the same commits must be worked out again.
        if !shallow, complete, point != nil { BranchPointCache.memo[key] = BranchPointCache.Answer(point: point) }
        return point
    }

    /// The branch point, and whether every lookup behind it answered (false: `fork` stands in for one that failed).
    private func branchPoint(_ directory: String, base: String, commits: [String]) -> (point: String?, complete: Bool) {
        guard let fork = mergeBase(directory, base: base, commits: commits) else { return (nil, false) }
        guard let head = commits.first, fork == head else { return (fork, true) }
        // The oldest commit on `base` itself that holds the tip: the merge when the branch was merged.
        guard let list = try? run(["rev-list", "--first-parent", "--ancestry-path", head + ".." + base], in: directory) else {
            return (fork, false)
        }
        guard let merge = list.split(whereSeparator: \.isNewline).last else { return (fork, true) }
        guard let before = mergeBase(directory, base: merge + "^1", commits: commits) else { return (fork, false) }
        return (before, true)
    }

    /// Everything that differs from `ref` (a commit the branch grew from): committed or not, plus untracked files from
    /// `status`. So work the agent already committed still shows up as a change of the branch.
    func changes(_ directory: String, since ref: String, status: GitStatus) throws -> [GitFileChange] {
        // The files and their lines from one diff (`--raw --numstat`), not two.
        var files = Self.parseRawNumstat(try run(["diff", "--raw", "--numstat", "-z", "-M", ref], in: directory))
        let known = Set(files.map(\.path))
        files += status.files.filter { $0.kind == .untracked && !known.contains($0.path) }
        return files
    }

    /// Number of commits this branch is ahead of (and behind) `base`.
    func divergence(_ directory: String, base: String) -> (ahead: Int, behind: Int)? {
        guard let text = try? run(["rev-list", "--left-right", "--count", base + "...HEAD"], in: directory) else { return nil }
        let parts = text.split(whereSeparator: { $0 == "\t" || $0 == " " || $0 == "\n" }).compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return (ahead: parts[1], behind: parts[0])
    }

    /// Diff of a single file relative to HEAD (or empty tree if no commits exist yet). `ignoreWhitespace` leaves out
    /// changes that only touch whitespace (`-w`).
    func diff(_ directory: String, file: GitFileChange, ignoreWhitespace: Bool = false) throws -> String {
        let whitespace = ignoreWhitespace ? ["-w"] : []
        if file.kind == .untracked {
            // Exit code 1 means "differences exist" here, not an error.
            return try run(["diff", "--no-color"] + whitespace + ["--no-index", "--", "/dev/null", file.path], in: directory,
                           okStatuses: [0, 1])
        }
        let base = hasCommits(directory) ? "HEAD" : Self.emptyTree
        var arguments = ["diff", "--no-color", "-M"] + whitespace + [base, "--"]
        if let old = file.oldPath { arguments.append(old) }
        arguments.append(file.path)
        return try run(arguments, in: directory)
    }

    /// One file between two snapshots (`to` nil: the files as they are now), for what a single turn changed. Always git's
    /// own patch (`--no-ext-diff`): a `diff.external` or `diff=<driver>` helper writes text Nook cannot read as a diff,
    /// and the batch (`diffs`) must give the same text.
    func diff(_ directory: String, path: String, from: String, to: String?, ignoreWhitespace: Bool = false) throws -> String {
        // `--no-relative`: headers name repository paths whatever `diff.relative` says, as the batch (`diffs`) reads them.
        var arguments = ["diff", "--no-color", "--no-ext-diff", "--no-relative", "-M"] + (ignoreWhitespace ? ["-w"] : []) + [from]
        if let to { arguments.append(to) }
        arguments += ["--", path]
        return try run(arguments, in: directory)
    }

    /// Makes `directory` a git repository (`git init`), for a session folder that becomes a project.
    func initRepository(_ directory: String) throws {
        _ = try run(["init"], in: directory)
    }

    // MARK: Commits

    /// The newest `count` commits of the current branch, newest first, for the diff panel's list of commits.
    func commits(_ directory: String, count: Int = 50) -> [GitCommitSummary] {
        guard hasCommits(directory),
              let text = try? run(["log", "-n", String(count), "--no-color", "--format=" + Self.logFormat], in: directory, timeout: 15)
        else { return [] }
        return Self.parseLog(text)
    }

    /// The files one commit changed, with their lines, against its first parent (the empty tree for the first commit).
    func changes(_ directory: String, commit: GitCommitSummary) throws -> [GitFileChange] {
        let parent = commit.parent ?? Self.emptyTree
        return Self.parseRawNumstat(try run(["diff", "--raw", "--numstat", "-z", "-M", parent, commit.id], in: directory))
    }

    /// Fields of `git log`, split by the unit separator, one commit per record separator: hash, parents, subject,
    /// author, author date (Unix seconds).
    static let logFormat = "%H%x1f%P%x1f%s%x1f%an%x1f%at%x1e"

    static func parseLog(_ text: String) -> [GitCommitSummary] {
        text.split(separator: "\u{1e}").compactMap { record in
            let fields = record.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\u{1f}")
            guard fields.count >= 5, !fields[0].isEmpty else { return nil }
            let parents = fields[1].split(separator: " ").map(String.init)
            return GitCommitSummary(id: fields[0], parent: parents.first, subject: fields[2], author: fields[3],
                                    date: TimeInterval(fields[4]).map { Date(timeIntervalSince1970: $0) })
        }
    }

    /// Lines added and removed per file between two snapshots (`to` nil: the files as they are now), keyed by the path
    /// relative to `directory`; for the numbers on what a single turn changed. `paths` nil: every file that differs.
    /// With `authored` (from `authoredPaths`), only those files are kept; a rename stays when either name is there.
    func lineCounts(_ directory: String, paths: [String]?, from: String, to: String?,
                    authored: Set<String>? = nil) throws -> [String: (added: Int?, removed: Int?)] {
        if let paths, paths.isEmpty { return [:] }
        var arguments = ["diff", "--numstat", "-z", "-M", "--relative", from]
        if let to { arguments.append(to) }
        if let paths { arguments += ["--"] + paths }
        let text = try run(arguments, in: directory)
        guard let authored else { return Self.parseNumstat(text) }
        return Self.parseNumstat(text) { path, previous in authored.contains(path) || previous.map(authored.contains) == true }
    }

    /// The files that work after snapshot `from` touched, up to snapshot `to` (relative to `directory`), when HEAD moved
    /// between them: what was uncommitted at either snapshot, what commits made since `since` changed, and what the
    /// commits that left HEAD changed. Files a pull, merge or rebase brought in come from older commits, so they are not
    /// here; for a merge only the paths where its result differs from Git's own merge count (its conflict fixes).
    /// Nil when HEAD did not move (every change is the turn's own) or Git cannot tell (it predates
    /// `--diff-merges=remerge`): then nothing is left out.
    func authoredPaths(_ directory: String, from: String, to: String, since: Date) -> Set<String>? {
        guard let start = snapshotHead(directory, from), let end = snapshotHead(directory, to), start != end else { return nil }
        // Typed step by step: as one literal, the CI runner's compiler gave up type-checking it in reasonable time.
        let names: [String] = ["--name-only", "-z", "--no-renames", "--no-ext-diff", "--relative"]
        let diff: [String] = ["diff"] + names
        let commits: [String] = ["log", "--format=", "--diff-merges=remerge"] + names
        let sinceArgument = "--since=@" + String(Int(since.timeIntervalSince1970))
        let lists: [[String]] = [
            diff + [start, from + "^{commit}"],
            diff + [end, to + "^{commit}"],
            commits + [end + ".." + start],
            commits + [sinceArgument, start + ".." + end],
        ]
        var paths = Set<String>()
        for arguments in lists {
            guard let text = try? run(arguments, in: directory) else { return nil }
            let found: [String] = text.split(separator: "\0").map { String($0).trimmingCharacters(in: CharacterSet.newlines) }
            paths.formUnion(found.filter { !$0.isEmpty })
        }
        return paths
    }

    /// The HEAD a snapshot was taken at: a checkpoint commit's parent, or the commit itself for a snapshot that is
    /// HEAD (`checkpointHead`). Nil before the first commit.
    private func snapshotHead(_ directory: String, _ ref: String) -> String? {
        guard let line = try? run(["show", "-s", "--format=%H%x1f%P%x1f%s", ref + "^{commit}"], in: directory) else { return nil }
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\u{1f}")
        guard fields.count == 3, !fields[0].isEmpty else { return nil }
        guard fields[2] == Self.checkpointMessage else { return fields[0] }
        return fields[1].split(separator: " ").first.map(String.init)
    }

    /// The message of every checkpoint commit (`checkpoint`).
    static let checkpointMessage = "Nook checkpoint"

    static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    // MARK: Worktrees

    func worktrees(_ repo: String) throws -> [GitWorktree] {
        Self.parseWorktrees(try run(["worktree", "list", "--porcelain"], in: repo))
    }

    /// Creates a new worktree with a new branch from `base`. Current directory and branch remain unchanged. With a
    /// `checkoutCache`, the files come from a cached checkout when one fits (true), else Git checks them out (false).
    @discardableResult
    func addWorktree(repo: String, path: String, branch: String, base: String, refreshBase: Bool = true,
                     checkoutCache: WorktreeCheckoutCache? = nil) throws -> Bool {
        guard hasCommits(repo) else { throw GitError("This repository has no commits yet; a worktree requires an initial commit.") }
        if refreshBase { refreshRemoteBase(base, in: repo) }
        guard refExists(base, in: repo) else { throw GitError("Base branch '\(base)' does not exist.") }
        guard isValidBranchName(branch, in: repo) else { throw GitError("'\(branch)' is not a valid branch name.") }
        guard !localBranchExists(branch, in: repo) else { throw GitError("Branch '\(branch)' already exists. Choose a different name.") }
        if remote == nil {
            guard !FileManager.default.fileExists(atPath: path) else { throw GitError("Directory \(path) already exists.") }
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        if remote == nil, let checkoutCache, checkoutCache.create(repo: repo, path: path, branch: branch, base: base) {
            try checkoutCache.runPostCheckoutHook(worktree: path)
            return true
        }
        do {
            // On another machine git makes the folders on the way itself.
            // No upstream: from `origin/main` git would otherwise make the new branch track main.
            try run(["worktree", "add", "--no-track", "-b", branch, "--", path, base], in: repo, timeout: 180)
        } catch {
            throw Self.friendlyWorktreeError(error, base: base)
        }
        refreshNewWorktreeIndex(path)
        return false
    }

    /// Rewrites a new worktree's index once, so Git stops re-reading its files. A checkout stamps most files in the
    /// second it writes the index, and Git re-hashes every file stamped in the index's own second or later ("racily
    /// clean") on each status, diff and add. Nook's own git calls never rewrite the index (`GIT_OPTIONAL_LOCKS=0`), so
    /// without this every status of the worktree reads all its files. Called before the worktree is handed out, inside
    /// the caller's `FolderLease`: the refresh holds `index.lock`, so in the background it would race the setup script's
    /// and the agent's own git commands. Failures are logged, never thrown.
    func refreshNewWorktreeIndex(_ path: String) {
        // Older Git (such as 2.30) skips the write when racy entries merely check out clean, hence `--force-write-index`.
        // A refresh re-reads every checked-out file, so it may take a while in a large repository.
        let refresh = { _ = try self.run(["update-index", "-q", "--refresh", "--force-write-index"], in: path, timeout: 300) }
        do {
            // On another machine its clock and the index's stamp cannot be compared from here: refresh once.
            guard remote == nil else { return try refresh() }
            let index = try run(["rev-parse", "--git-path", "index"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
            let indexPath = index.hasPrefix("/") ? index : URL(fileURLWithPath: path).appendingPathComponent(index).path
            let checkoutSecond = Self.modificationSecond(indexPath)
            try refresh()
            guard let checkoutSecond, let refreshedSecond = Self.modificationSecond(indexPath),
                  refreshedSecond <= checkoutSecond else { return }
            // The refresh finished within the checkout's second, so its index is just as racy. Wait that second out (file
            // stamps can trail the clock by a kernel tick) and refresh again. Two seconds or more means this clock does not
            // match the file stamps, as on a share stamped by another machine, so it cannot say when that second ends.
            let delay = Self.racyRefreshDelay(indexSecond: checkoutSecond, now: Date())
            guard let delay else { return }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            try refresh()
        } catch {
            NSLog("Nook: refreshing the index of new worktree %@ failed; Git keeps re-reading its files until it is rewritten: %@",
                  path, error.localizedDescription)
        }
    }

    /// Seconds to wait before a second index refresh, so it lands after the second the index was written in (plus 50 ms
    /// for a kernel tick). Nil when that is two seconds or more away: the file stamps do not follow this clock.
    static func racyRefreshDelay(indexSecond: Int, now: Date) -> TimeInterval? {
        let delay = Double(indexSecond + 1) + 0.05 - now.timeIntervalSince1970
        return delay >= 2 ? nil : max(0, delay)
    }

    /// The whole second a file was last modified in, nil when it cannot be read.
    private static func modificationSecond(_ path: String) -> Int? {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
        return Int(date.timeIntervalSince1970.rounded(.down))
    }

    /// Checks out the submodules of a new worktree as `mode` says; nothing without a `.gitmodules`. Throws Git's error.
    func updateSubmodules(_ worktree: String, mode: SubmoduleMode) throws {
        guard mode != .skip else { return }
        if remote == nil {
            guard FileManager.default.fileExists(atPath: worktree + "/.gitmodules") else { return }
        } else {
            guard (try? run(["ls-files", "--error-unmatch", ".gitmodules"], in: worktree)) != nil else { return }
        }
        var arguments = ["submodule", "update", "--init"]
        if mode == .recursive { arguments.append("--recursive") }
        try run(arguments, in: worktree, timeout: 900)
    }

    /// Checks out an existing branch in a new worktree: a session's worktree that was removed, coming back.
    func addWorktree(repo: String, path: String, existingBranch branch: String) throws {
        guard localBranchExists(branch, in: repo) else { throw GitError("Branch '\(branch)' does not exist.") }
        if remote == nil {
            guard !FileManager.default.fileExists(atPath: path) else { throw GitError("Directory \(path) already exists.") }
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        do {
            try run(["worktree", "add", "--", path, branch], in: repo, timeout: 180)
        } catch {
            throw Self.friendlyWorktreeError(error, base: branch)
        }
        refreshNewWorktreeIndex(path)
    }

    /// Makes a session's branch again from the remote (it is gone here) in a new worktree, tracking `origin/<branch>`.
    func addWorktree(repo: String, path: String, remoteBranch branch: String, remote: String = "origin") throws {
        guard !localBranchExists(branch, in: repo) else { return try addWorktree(repo: repo, path: path, existingBranch: branch) }
        if self.remote == nil {
            guard !FileManager.default.fileExists(atPath: path) else { throw GitError("Directory \(path) already exists.") }
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        do {
            try run(["worktree", "add", "--track", "-b", branch, "--", path, "\(remote)/\(branch)"], in: repo, timeout: 180)
        } catch {
            throw Self.friendlyWorktreeError(error, base: branch)
        }
        refreshNewWorktreeIndex(path)
    }

    /// Brings a pull request's head into its local branch. Never forced: a local branch with commits of its own refuses.
    func fetchPullRequest(_ plan: PullRequestCheckoutPlan, in repo: String) throws {
        _ = try run(["fetch", "origin", "\(plan.ref):refs/heads/\(plan.branch)"], in: repo, timeout: 180)
        if plan.tracksOrigin { _ = try? run(["branch", "--set-upstream-to=origin/\(plan.branch)", plan.branch], in: repo) }
    }

    /// Forgets worktrees whose folder is gone, so their path can be used again.
    func pruneWorktrees(_ repo: String) {
        _ = try? run(["worktree", "prune"], in: repo)
    }

    /// Git's "already checked out" refusal in words you can act on.
    static func friendlyWorktreeError(_ error: Error, base: String) -> Error {
        let text = error.localizedDescription
        guard text.range(of: #"is already (used by worktree at|checked out at)"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            return error
        }
        var location = ""
        if let quote = text.range(of: #"(?:worktree at|checked out at) '([^']+)'"#, options: .regularExpression) {
            location = String(text[quote]).components(separatedBy: "'").dropFirst().first ?? ""
        }
        return GitError("'\(base)' is already checked out in another worktree\(location.isEmpty ? "" : " (\(location))"). Start from another branch, or remove that worktree first.")
    }

    /// Removes a worktree. Only worktrees registered by Git for this repository, and never the main root.
    /// Without `force`, Git rejects removal if uncommitted changes exist.
    func removeWorktree(repo: String, path: String, force: Bool) throws {
        let target = WorkspacePathPolicy.normalize(path)
        let known = try worktrees(repo)
        guard let match = known.first(where: { WorkspacePathPolicy.normalize($0.path) == target }) else {
            throw GitError("Git does not recognize a worktree at \(path).")
        }
        guard !match.isMain else { throw GitError("This is the main repository directory; Nook never deletes it.") }
        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(match.path)
        try run(arguments, in: repo, timeout: 120)
    }

    /// Writes `path` as it is in `ref` to `destination`, byte for byte (from `stdoutData`: `run` decodes its output as
    /// text, which would spoil an image). False when `ref` has no such file, or Git did not finish in time; on this Mac only.
    func exportFile(repo: String, ref: String, path: String, to destination: URL) -> Bool {
        guard remote == nil, !ref.hasPrefix("-"), (try? run(["cat-file", "-e", "\(ref):\(path)"], in: repo)) != nil else { return false }
        // Through `ProcessRunner` like every other git call: a deadline, and both pipes drained.
        guard let output = try? raw(["-C", repo, "cat-file", "blob", "\(ref):\(path)"], in: repo, timeout: 60),
              output.status == 0, !output.timedOut else { return false }
        let fm = FileManager.default
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? output.stdoutData.write(to: destination, options: .atomic)) != nil
    }

    /// Deletes a branch only if already merged (`git branch -d`, never -D).
    func deleteMergedBranch(repo: String, branch: String) throws {
        try run(["branch", "-d", branch], in: repo)
    }

    // MARK: Clone

    /// Only standard Git URLs (https, ssh, git@host:path); never anything that could be parsed as a flag.
    static func isCloneURL(_ url: String) -> Bool {
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("-"), !clean.contains(" "), clean.count < 500 else { return false }
        if clean.hasPrefix("https://") || clean.hasPrefix("ssh://") { return URL(string: clean)?.host != nil }
        // scp style: git@github.com:owner/repo.git
        return clean.range(of: #"^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._/~-]+$"#, options: .regularExpression) != nil
    }

    /// Folder name git clone would choose: "repo" from ".../repo.git".
    static func cloneFolderName(_ url: String) -> String {
        var last = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while last.hasSuffix("/") { last.removeLast() }
        last = String(last.split(whereSeparator: { $0 == "/" || $0 == ":" }).last ?? "repo")
        if last.hasSuffix(".git") { last.removeLast(4) }
        return WorktreeNaming.slug(last, limit: 60)
    }

    /// Clones into <parent>/<name>, a repository page URL its repository. The directory must not exist yet, or be empty.
    func clone(url: String, into parent: String) throws -> String {
        let clean = CloneLayout.repositoryURL(fromPage: url)
        guard Self.isCloneURL(clean) else { throw GitError("Not a recognized Git URL (https://… or git@host:path).") }
        let target = URL(fileURLWithPath: parent, isDirectory: true).appendingPathComponent(Self.cloneFolderName(clean)).path
        guard CloneLayout.prepareCloneTarget(target) else { throw GitError("Directory \(target) already exists and is not empty.") }
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let output = try raw(["clone", "--", clean, target], in: parent, timeout: 900)
        guard output.status == 0 else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitError(message.isEmpty ? "Clone failed." : message)
        }
        return target
    }

    // MARK: Committing and Pushing

    /// Stages precisely these files and commits them with your message.
    func commit(_ directory: String, message: String, paths: [String]) throws -> String {
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw GitError("A commit requires a message.") }
        guard !paths.isEmpty else { throw GitError("Select at least one file.") }
        try run(["add", "-A", "--"] + paths, in: directory)
        try run(["commit", "-m", clean], in: directory, timeout: 120)
        return try run(["rev-parse", "--short", "HEAD"], in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Switches the working copy to an existing local branch. Git itself refuses when uncommitted changes would be lost.
    func checkout(_ directory: String, branch: String) throws {
        guard !branch.isEmpty, !branch.hasPrefix("-") else { throw GitError("Invalid branch name.") }
        try run(["checkout", branch], in: directory, timeout: 60)
    }

    /// Pushes the current branch to `remote` and sets upstream. Never force.
    func push(_ directory: String, remote: String, branch: String) throws {
        guard remotes(directory).contains(remote) else { throw GitError("Remote '\(remote)' does not exist.") }
        try run(["push", "--set-upstream", remote, "HEAD:refs/heads/" + branch], in: directory, timeout: 300)
    }

    // MARK: Parsing Git Output (testable independently)

    static func parseStatus(_ text: String) -> GitStatus {
        var status = GitStatus()
        var entries = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        if let first = entries.first, first.hasPrefix("## ") {
            entries = entries.dropFirst()
            parseBranchLine(String(first.dropFirst(3)), into: &status)
        }
        while let entry = entries.first {
            entries = entries.dropFirst()
            guard entry.count >= 4 else { continue }
            let chars = Array(entry)
            let x = chars[0]
            let y = chars[1]
            let path = String(chars[3...])
            var oldPath: String?
            if x == "R" || x == "C" || y == "R" || y == "C" {
                oldPath = entries.first
                entries = entries.dropFirst()
            }
            let kind: GitChangeKind
            if x == "?" {
                kind = .untracked
            } else if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
                kind = .conflicted
            } else if x == "R" || y == "R" {
                kind = .renamed
            } else if x == "C" || y == "C" {
                kind = .copied
            } else if x == "A" {
                kind = .added
            } else if x == "D" || y == "D" {
                kind = .deleted
            } else if x == "T" || y == "T" {
                kind = .typeChanged
            } else {
                kind = .modified
            }
            if x == "!" { continue }
            status.files.append(GitFileChange(path: path, oldPath: oldPath, kind: kind,
                                              staged: x != " " && x != "?", unstaged: y != " "))
        }
        return status
    }

    private static func parseBranchLine(_ line: String, into status: inout GitStatus) {
        var head = line
        if let bracket = head.range(of: " [") {
            let info = head[bracket.upperBound...].dropLast()
            for part in info.split(separator: ",") {
                let words = part.trimmingCharacters(in: .whitespaces).split(separator: " ")
                if words.count == 2, let count = Int(words[1]) {
                    if words[0] == "ahead" { status.ahead = count }
                    if words[0] == "behind" { status.behind = count }
                }
            }
            head = String(head[..<bracket.lowerBound])
        }
        if head.hasPrefix("HEAD (no branch)") {
            status.detached = true
            return
        }
        if head.hasPrefix("No commits yet on ") {
            status.branch = String(head.dropFirst("No commits yet on ".count))
            return
        }
        let parts = head.components(separatedBy: "...")
        status.branch = parts[0]
        if parts.count > 1 { status.upstream = parts[1] }
    }

    /// `git diff --name-status -z`: the kind of change per path; a rename or copy carries its old path.
    static func parseNameStatus(_ text: String) -> [GitFileChange] {
        var files: [GitFileChange] = []
        var fields = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let code = fields.first?.first {
            fields = fields.dropFirst()
            var oldPath: String?
            if code == "R" || code == "C" {
                oldPath = fields.first
                fields = fields.dropFirst()
            }
            guard let path = fields.first else { break }
            fields = fields.dropFirst()
            let kind: GitChangeKind
            switch code {
            case "A": kind = .added
            case "D": kind = .deleted
            case "R": kind = .renamed
            case "C": kind = .copied
            case "T": kind = .typeChanged
            case "U": kind = .conflicted
            default: kind = .modified
            }
            files.append(GitFileChange(path: path, oldPath: oldPath, kind: kind, staged: false, unstaged: false))
        }
        return files
    }

    /// `git diff --numstat -z`: lines added and removed per path (nil for binary files).
    /// `keep` decides per file (its path, and the old one of a rename) whether it is in the result.
    static func parseNumstat(_ text: String, keep: (String, String?) -> Bool = { _, _ in true }) -> [String: (added: Int?, removed: Int?)] {
        var result: [String: (added: Int?, removed: Int?)] = [:]
        var fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
        while let entry = fields.first {
            fields = fields.dropFirst()
            let parts = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { continue }
            let added = Int(parts[0])
            let removed = Int(parts[1])
            var path = parts[2]
            var previous: String?
            if path.isEmpty {
                // Renamed: followed by old and new path.
                previous = fields.first
                fields = fields.dropFirst()
                path = fields.first ?? ""
                fields = fields.dropFirst()
            }
            if !path.isEmpty, keep(path, previous) { result[path] = (added, removed) }
        }
        return result
    }

    static func parseWorktrees(_ text: String) -> [GitWorktree] {
        var result: [GitWorktree] = []
        for block in text.components(separatedBy: "\n\n") {
            var path = ""
            var head = ""
            var branch: String?
            var locked = false
            var prunable = false
            var bare = false
            for line in block.split(separator: "\n").map(String.init) {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                else if line.hasPrefix("HEAD ") { head = String(line.dropFirst(5)) }
                else if line.hasPrefix("branch ") {
                    let ref = String(line.dropFirst(7))
                    branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : ref
                }
                else if line.hasPrefix("locked") { locked = true }
                else if line.hasPrefix("prunable") { prunable = true }
                else if line == "bare" { bare = true }
            }
            guard !path.isEmpty, !bare else { continue }
            result.append(GitWorktree(path: path, head: head, branch: branch, isMain: result.isEmpty,
                                      locked: locked, prunable: prunable))
        }
        return result
    }

    /// Lines in a new text file; nil for large or binary files.
    static func lineCount(of path: String) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int, size < 2_000_000,
              let data = FileManager.default.contents(atPath: path), !data.contains(0) else { return nil }
        guard !data.isEmpty else { return 0 }
        let newlines = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        return data.last == 0x0A ? newlines : newlines + 1
    }
}
