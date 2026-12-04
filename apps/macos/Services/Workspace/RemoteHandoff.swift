import Foundation

// "Continue on…": a session moves to another place (this Mac or one of your machines over SSH) and goes on there with the
// same agent. Its worktree state goes along (a temporary branch pushed and fetched when both places share the remote,
// else a copy with rsync), and the agent resumes its own conversation there when its CLI can read a copied
// conversation file (`ConversationImportRoute`); any other agent starts from the summary a switch or a fork hands over
// (`ContextHandoff`). Foundation only and pure, so the plans are tested apart from the app; `WorkspaceManager+RemoteHandoff`
// carries them out.

/// Where a session can run: this Mac, or a saved machine (`RemoteMachine.id`).
enum HandoffPlace: Hashable, Sendable {
    case thisMac
    case machine(String)

    var machineID: String? {
        if case .machine(let id) = self { return id }
        return nil
    }

    /// The place a session runs now: a machine when it has a remote target, else this Mac.
    static func of(_ run: WorkspaceRun) -> HandoffPlace {
        run.remote.map { .machine($0.machineID) } ?? .thisMac
    }

    /// The places a session can move to: this Mac and every machine, without the one it is on, in the machines' order.
    /// A machine that needs a password Nook does not have yet is left out (`unlocked`).
    static func targets(from current: HandoffPlace, machines: [RemoteMachine], unlocked: (RemoteMachine) -> Bool) -> [HandoffPlace] {
        var places: [HandoffPlace] = current == .thisMac ? [] : [.thisMac]
        for machine in machines where HandoffPlace.machine(machine.id) != current && unlocked(machine) {
            places.append(.machine(machine.id))
        }
        return places
    }
}

/// How an agent's own conversation can be carried to another place, so it resumes there instead of starting from a
/// summary. See `ProviderCapabilities.conversationImport` and docs/INTEGRATIONS.md.
enum ConversationImportRoute: String, Sendable {
    /// Claude Code: `<config>/projects/<folder with every character but A–Z, a–z and 0–9 as ->/<session>.jsonl`, resumed
    /// with `--resume <session>` from that folder.
    case claudeProjects
    /// Codex: `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-…-<thread>.jsonl`, found by its thread id wherever it is
    /// (`thread/resume`, `codex resume`), so the file keeps its date folders.
    case codexRollouts
    /// Pi: `<agent dir>/sessions/--<folder with / as ->--/<time>_<id>.jsonl`, resumed with `--session <file>`.
    case piSessions
    /// The agent keeps its conversation where a copied file cannot be picked up (a database, a folder named by a hash
    /// its CLI owns, or only in the agent's own service): the new place starts from a summary.
    case none
}

/// The files an agent's conversation lives in, on any place, by its folder and session. Paths are plain strings: they
/// are paths on whichever machine the conversation is on.
enum ConversationPaths {
    /// The folder name Claude Code files a project's conversations under: every UTF-16 unit that is not an ASCII letter
    /// or digit becomes `-` (`/Users/me/app.v2` → `-Users-me-app-v2`).
    static func claudeProjectFolder(cwd: String) -> String {
        String(cwd.utf16.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return Character(UnicodeScalar(unit)!)
            default: return "-"
            }
        })
    }

    /// The folder name Pi files a project's sessions under: `--` around the path without its leading `/`, with `/`,
    /// `\` and `:` as `-` (`/Users/me/app` → `--Users-me-app--`).
    static func piFolder(cwd: String) -> String {
        var path = Substring(cwd)
        while path.first == "/" || path.first == "\\" { path = path.dropFirst() }
        let body = String(path.map { "/\\:".contains($0) ? "-" : $0 })
        return "--" + body + "--"
    }

    /// The agent's own folder on a place, from that place's home: what Nook passes as the home of `route` there.
    static func agentHome(_ route: ConversationImportRoute, home: String) -> String? {
        switch route {
        case .claudeProjects: return join(home, ".claude")
        case .codexRollouts: return join(home, ".codex")
        case .piSessions: return join(home, ".pi/agent")
        case .none: return nil
        }
    }

    /// A `sh` script that prints the conversation's file, when it is there: `$1` the agent's folder, `$2` the session,
    /// `$3` the folder the session worked in. Run with `sh -c <script> sh <agent home> <session> <cwd>` on the place the
    /// session ran on, so one script serves this Mac and every machine. Prints nothing when it is not found.
    static func findScript(_ route: ConversationImportRoute) -> String? {
        switch route {
        case .claudeProjects:
            // The folder it ran in first (`$4`, its encoded name), then any project folder with that session.
            return #"f="$1/projects/$4/$2.jsonl"; if [ -f "$f" ]; then printf '%s\n' "$f"; exit 0; fi; "#
                + #"for f in "$1"/projects/*/"$2".jsonl; do if [ -f "$f" ]; then printf '%s\n' "$f"; exit 0; fi; done; exit 0"#
        case .codexRollouts:
            return #"find "$1/sessions" -type f -name "rollout-*$2.jsonl" 2>/dev/null | head -n 1; exit 0"#
        case .piSessions:
            // Pi's session is its file already; an id alone is looked up among the sessions of every folder.
            return #"case "$2" in /*) if [ -f "$2" ]; then printf '%s\n' "$2"; fi; exit 0;; esac; "#
                + #"for f in "$1"/sessions/*/*_"$2".jsonl; do if [ -f "$f" ]; then printf '%s\n' "$f"; exit 0; fi; done; exit 0"#
        case .none:
            return nil
        }
    }

    /// The arguments after `sh -c <script> sh` for `findScript`.
    static func findArguments(_ route: ConversationImportRoute, agentHome: String, session: String, cwd: String) -> [String] {
        [agentHome, session, cwd] + (route == .claudeProjects ? [claudeProjectFolder(cwd: cwd)] : [])
    }

    /// Where the conversation goes on the new place, and the session id the agent resumes there. Nil when the route
    /// carries nothing, or the source file says too little (an empty path).
    static func target(_ route: ConversationImportRoute, agentHome: String, cwd: String, session: String,
                       sourceFile: String) -> (path: String, session: String)? {
        let file = sourceFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !file.isEmpty, !agentHome.isEmpty, !cwd.isEmpty else { return nil }
        let name = (file as NSString).lastPathComponent
        switch route {
        case .claudeProjects:
            guard !session.isEmpty else { return nil }
            return (join(agentHome, "projects/" + claudeProjectFolder(cwd: cwd) + "/" + session + ".jsonl"), session)
        case .codexRollouts:
            // The date folders go along: Codex finds the file by its thread id, and its own listing sorts by them.
            let relative = file.range(of: "/sessions/").map { String(file[$0.upperBound...]) } ?? name
            return (join(agentHome, "sessions/" + relative), session)
        case .piSessions:
            let path = join(agentHome, "sessions/" + piFolder(cwd: cwd) + "/" + name)
            return (path, path)
        case .none:
            return nil
        }
    }

    /// The conversation's bytes for its new folder. Pi's session header (its first line, `"type": "session"`) and
    /// Codex's `session_meta` (its first line, `payload.cwd`) name the folder the session works in, and Pi does not resume
    /// a file whose header names another folder; both get the new one. Every other line, and any file whose first line
    /// is not that, stays byte for byte as it was.
    static func rebased(_ route: ConversationImportRoute, data: Data, cwd: String) -> Data {
        guard route == .piSessions || route == .codexRollouts, !cwd.isEmpty else { return data }
        let newline = data.firstIndex(of: 0x0A) ?? data.endIndex
        guard var header = (try? JSONSerialization.jsonObject(with: data[data.startIndex..<newline])) as? [String: Any] else { return data }
        switch route {
        case .piSessions:
            guard header["type"] as? String == "session", header["cwd"] != nil else { return data }
            header["cwd"] = cwd
        case .codexRollouts:
            guard header["type"] as? String == "session_meta", var payload = header["payload"] as? [String: Any],
                  payload["cwd"] != nil else { return data }
            payload["cwd"] = cwd
            header["payload"] = payload
        case .claudeProjects, .none:
            return data
        }
        guard let line = try? JSONSerialization.data(withJSONObject: header, options: [.withoutEscapingSlashes, .sortedKeys]) else { return data }
        return line + data[newline...]
    }

    /// A `sh` script that writes stdin to `$1`, making its folder first, and replaces the file in one step.
    static let writeScript = #"umask 077; mkdir -p "${1%/*}" && cat > "$1.nook-$$" && mv -f "$1.nook-$$" "$1""#

    private static func join(_ base: String, _ rest: String) -> String {
        base.hasSuffix("/") ? base + rest : base + "/" + rest
    }
}

/// How a session's folder goes to the new place.
enum WorktreeTransfer: String, Equatable, Sendable {
    /// Both places have the repository with the same remote: the work in progress is committed to a temporary branch,
    /// pushed there and fetched on the other side into a new worktree, with the changes uncommitted again.
    case git
    /// No shared remote: the folder is copied with rsync (without what `.gitignore` leaves out).
    case copy
}

enum RemoteHandoff {
    /// `git` when both places know the repository under the same remote (compared as `RemoteRepository.key`, so an SSH
    /// and an HTTPS address of one repository are the same), else `copy`.
    static func transfer(sourceRemote: String?, targetRemote: String?) -> WorktreeTransfer {
        guard let source = clean(sourceRemote), let target = clean(targetRemote) else { return .copy }
        let left = RemoteRepository.detect(remoteURL: source)?.key ?? source.lowercased()
        let right = RemoteRepository.detect(remoteURL: target)?.key ?? target.lowercased()
        return left == right ? .git : .copy
    }

    /// The temporary branch the work in progress travels on: pushed by the old place, deleted by the new one once fetched.
    static func handoffBranch(_ session: UUID) -> String {
        "nook/handoff/" + session.uuidString.lowercased().prefix(8)
    }

    /// The local ref the snapshot is kept under while it travels (outside `refs/heads`, so no branch list shows it).
    static func handoffRef(_ session: UUID) -> String {
        "refs/nook/handoff/" + session.uuidString.lowercased()
    }

    /// The branch the session continues on there: its own when the new place has no branch of that name yet, else the
    /// name with `-moved-<4>` added so a branch there is never reset. A session without a branch gets `nook/moved-<8>`.
    static func branchName(_ branch: String?, existsThere: Bool, session: UUID) -> String {
        let id = session.uuidString.lowercased()
        let base = clean(branch) ?? "nook/moved-" + id.prefix(8)
        return existsThere ? base + "-moved-" + id.prefix(4) : base
    }

    /// The project on this Mac a session belongs to, the key `RemoteMachine.projectFolders` uses: its own folder for a
    /// session here, or the project whose folder on `machine` is the session's repository there.
    static func localProject(of run: WorkspaceRun, machine: RemoteMachine?) -> String? {
        guard run.remote != nil else { return clean(run.repoRoot) ?? clean(run.projectPath) }
        guard let folders = machine?.projectFolders else { return nil }
        let there = [run.repoRoot, run.projectPath].compactMap(clean).map(trimmedSlash)
        return folders.first { there.contains(trimmedSlash($0.value)) }?.key
    }

    /// The `rsync` arguments that copy the folder `source` into `destination` (both already made): `-a` keeps modes and
    /// times, `.gitignore` files leave out builds and dependencies, and a worktree's `.git` file (a pointer to a
    /// repository on the old place) stays behind. `shell` is the ssh command for a remote side (`sshCommand`).
    static func rsyncArguments(source: String, destination: String, shell: String?, skipGitFile: Bool) -> [String] {
        var arguments = ["-a", "--filter=:- .gitignore"]
        if skipGitFile { arguments.append("--exclude=/.git") }
        if let shell { arguments += ["-e", shell] }
        return arguments + [withSlash(source), withSlash(destination)]
    }

    /// `host:path` for rsync. A path from the home stays relative to it there.
    static func rsyncRemote(host: String, path: String) -> String {
        host + ":" + path
    }

    /// The ssh command rsync runs (`-e`), with the machine's port, key file, password mode and shared connection.
    static func sshCommand(port: Int?, identityFile: String?, password: Bool) -> String {
        var parts = [RemoteLaunch.ssh] + RemoteLaunch.authentication(password: password ? "" : nil)
        parts += ["-o", "ConnectTimeout=10", "-o", "ControlMaster=auto", "-o", "ControlPath=/tmp/nook-ssh-%C", "-o", "ControlPersist=120"]
        parts += RemoteLaunch.destination(port: port, identityFile: identityFile)
        return parts.map(CustomAgents.quote).joined(separator: " ")
    }

    private static func clean(_ text: String?) -> String? {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func trimmedSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func withSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }
}
