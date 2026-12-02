import Foundation

/// The projects a session works in besides its own: a chat started in Nook that also edits files in a monorepo is
/// "Nook + monorepo" in the list. Shared by sessions Nook runs (`recordFileChange`) and sessions known from hooks, for every
/// agent alike: both learn of a changed file and ask here whether it lies in another project.
///
/// A project is the repository's own folder (its main checkout): a file in a worktree of the same repository is the same
/// project, and a file outside any repository (a scratch file, a config in the home folder) is none. What is remembered is
/// the checkout the files were written in (the main checkout or one of its worktrees), so the session panel can show that
/// checkout's branch, changes and git action beside the session's own (`SessionPanel`).
enum SessionProjects {
    /// At most this many other projects are remembered for one session.
    static let limit = 6

    /// `projects` with the checkout of `file` added when it is another project than the session's own folder `own`;
    /// nil when nothing changes (the file is in its own project, in no project, or its checkout is already listed).
    static func adding(file: String, own: String, to projects: [String]) -> [String]? {
        guard file.hasPrefix("/"), !own.isEmpty, projects.count < limit else { return nil }
        // Inside the session's own folder: nothing to look up.
        if file.hasPrefix(own.hasSuffix("/") ? own : own + "/") { return nil }
        guard let found = locate((file as NSString).deletingLastPathComponent) else { return nil }
        if found.root == root(of: own) || projects.contains(found.checkout) { return nil }
        return projects + [found.checkout]
    }

    /// Standardizes a project folder path so duplicates (trailing slashes, `~`, `..`) compare equal.
    static func normalized(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return "" }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    /// Whether two folders refer to the same project: equal path, or two checkouts/worktrees of the same Git repo.
    static func isSameProject(_ a: String, as b: String) -> Bool {
        let lhs = normalized(a), rhs = normalized(b)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        if let rootA = root(of: lhs), let rootB = root(of: rhs) { return rootA == rootB }
        return false
    }

    /// `projects` with an explicitly chosen folder added, or nil when nothing changes (empty, invalid, root/home,
    /// same project as the session's primary folder or worktree, already listed, or past `limit`).
    static func adding(project folder: String, own: String, primary: String = "", to projects: [String]) -> [String]? {
        guard projects.count < limit else { return nil }
        let clean = normalized(folder)
        let home = normalized(NSHomeDirectory())
        guard !clean.isEmpty, clean != "/", clean != home else { return nil }
        if !own.isEmpty, isSameProject(clean, as: own) { return nil }
        if !primary.isEmpty, isSameProject(clean, as: primary) { return nil }
        if projects.contains(where: { isSameProject($0, as: clean) }) { return nil }
        return projects + [clean]
    }

    /// `projects` with `folder` (or another checkout of the same project) removed, or nil when it was not listed.
    static func removing(project folder: String, from projects: [String]) -> [String]? {
        let clean = normalized(folder)
        guard !clean.isEmpty else { return nil }
        let kept = projects.filter { !isSameProject($0, as: clean) }
        return kept.count == projects.count ? nil : kept
    }

    /// Deduplicates and validates an initial list of extra projects against the session's primary folder.
    static func sanitized(_ projects: [String], own: String, primary: String = "") -> [String] {
        var result: [String] = []
        for path in projects {
            if let next = adding(project: path, own: own, primary: primary, to: result) {
                result = next
            }
        }
        return result
    }

    /// Only directories that currently exist on disk, so a moved or deleted folder never breaks agent CLI flags.
    static func existing(_ projects: [String]) -> [String] {
        let fm = FileManager.default
        var seen: Set<String> = []
        return projects.compactMap { raw in
            let path = normalized(raw)
            guard !path.isEmpty, seen.insert(path).inserted else { return nil }
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue ? path : nil
        }
    }

    /// Symlink-resolved existing directories (needed by macOS Seatbelt / Codex `writableRoots`, e.g. `/var` -> `/private/var`).
    static func resolvedPaths(_ projects: [String]) -> [String] {
        var seen: Set<String> = []
        return existing(projects).compactMap { path in
            let resolved = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
            return seen.insert(resolved).inserted ? resolved : nil
        }
    }

    /// A note telling the agent which extra projects are attached when they changed since the agent was last told;
    /// nil when nothing changed (including when a session starts or stays with no extra projects).
    static func pendingNote(current: [String], told: [String]?, primary: String, name: (String) -> String) -> String? {
        let previous = told ?? []
        guard current != previous else { return nil }
        let added = current.filter { path in !previous.contains(where: { isSameProject($0, as: path) }) }
        let removed = previous.filter { path in !current.contains(where: { isSameProject($0, as: path) }) }
        var lines: [String] = []
        if previous.isEmpty {
            lines.append("This session works across multiple projects. Your working directory is the primary project (\(primary)).")
        } else {
            if !added.isEmpty {
                let list = added.map { "\(name($0)) (\($0))" }.joined(separator: ", ")
                lines.append("Additional project(s) attached to this session: \(list).")
            }
            if !removed.isEmpty {
                let list = removed.map { "\(name($0)) (\($0))" }.joined(separator: ", ")
                lines.append("Additional project(s) removed from this session: \(list).")
            }
        }
        if current.isEmpty {
            lines.append("No additional projects are currently attached; focus on the primary project (\(primary)).")
        } else {
            lines.append("Currently attached additional projects (you may read and work across them as needed):")
            for path in current {
                lines.append("- \(name(path)): \(path)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Attaches a projects update note to `text` inside `<nook_context>` without mutating the system prompt.
    static func attachNote(_ note: String, to text: String) -> String {
        ContextRefs.attachMode("projects", note, to: text)
    }

    /// The files a tool call wrote, absolute, as a hook reports it: the path of an edit or write (Claude Code, Gemini CLI,
    /// Cursor, …), or every file a patch touches (Codex's `apply_patch`). Relative paths are read from `cwd`.
    static func writtenFiles(tool: String, input: [String: Any], cwd: String) -> [String] {
        changedFiles(tool: tool, input: input).map { absolute($0.path, cwd: cwd) }
    }

    /// `path` as it is when absolute, else read from `cwd`.
    static func absolute(_ path: String, cwd: String) -> String {
        if path.hasPrefix("/") || cwd.isEmpty { return path }
        return URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(path).standardizedFileURL.path
    }

    /// The files a call changes as the agent named them, each with how ("modified", "written", "deleted"): the file
    /// of an edit, write or delete of any agent (`CanonicalTool`), or every file a patch touches. Empty for a call that
    /// changes no file.
    static func changedFiles(tool: String, input: [String: Any]) -> [(path: String, kind: String)] {
        switch CanonicalTool.kind(tool) {
        case .edit:
            // str_replace_editor's create writes a whole file.
            if case .write = EditPatch.change(tool: tool, input: input) {
                return ToolInput.path(input).map { [($0, "written")] } ?? []
            }
            return ToolInput.path(input).map { [($0, "modified")] } ?? []
        case .write:
            return ToolInput.path(input).map { [($0, "written")] } ?? []
        case .delete:
            return ToolInput.path(input).map { [($0, "deleted")] } ?? []
        case .patch:
            let patch = (input["input"] as? String) ?? (input["patch"] as? String) ?? (input["command"] as? String) ?? ""
            return patchChanges(patch)
        default:
            return []
        }
    }

    /// The files an `apply_patch` patch adds, updates, deletes or moves to, each with how.
    static func patchChanges(_ patch: String) -> [(path: String, kind: String)] {
        let heads = [("*** Add File: ", "written"), ("*** Update File: ", "modified"), ("*** Delete File: ", "deleted"),
                     ("*** Move to: ", "written")]
        var files: [(path: String, kind: String)] = []
        for line in patch.split(separator: "\n") {
            guard let head = heads.first(where: { line.hasPrefix($0.0) }) else { continue }
            let path = line.dropFirst(head.0.count).trimmingCharacters(in: .whitespaces)
            if !path.isEmpty, !files.contains(where: { $0.path == path }) { files.append((path, head.1)) }
        }
        return files
    }

    /// The files an `apply_patch` patch adds, updates, deletes or moves to.
    static func patchFiles(_ patch: String) -> [String] {
        patchChanges(patch).map(\.path)
    }

    /// The names the list shows for `projects`, in the order they were found, without the session's own name.
    static func names(_ projects: [String], own: String, name: (String) -> String) -> [String] {
        var seen: Set<String> = [own]
        return projects.map(name).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// "Nook + monorepo", or "Nook + monorepo +2" when there are more than fit.
    static func label(own: String, others: [String], shown: Int = 1) -> String {
        guard !others.isEmpty else { return own }
        let named = others.prefix(shown).joined(separator: " + ")
        let rest = others.count - shown
        return own + " + " + named + (rest > 0 ? " +\(rest)" : "")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Location?] = [:]

    /// Where a folder lies in git: the top of the working tree it is in (`checkout`, a main checkout or a linked
    /// worktree) and the repository's main checkout (`root`, the project).
    struct Location: Equatable, Sendable {
        var checkout: String
        var root: String
    }

    /// The main checkout of the repository `folder` is in, read from `.git` without a git process; nil outside a
    /// repository, or for the home folder itself. Remembered per folder: a session changes many files in few folders.
    static func root(of folder: String) -> String? { locate(folder)?.root }

    /// The top of the working tree `folder` is in: the main checkout, or the linked worktree it lies in.
    static func checkout(of folder: String) -> String? { locate(folder)?.checkout }

    static func locate(_ folder: String) -> Location? {
        if let hit = lock.withLock({ cache[folder] }) { return hit }
        let found = read(folder)
        lock.withLock {
            if cache.count > 2_000 { cache.removeAll() }
            cache[folder] = found
        }
        return found
    }

    private static func read(_ folder: String) -> Location? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var url = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
        for _ in 0..<24 {
            let path = url.path
            if path == "/" || path == home { return nil }
            let dotGit = url.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return Location(checkout: path, root: path) }
                // A linked worktree: ".git" is a file "gitdir: <repo>/.git/worktrees/<name>"; its project is <repo>.
                guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                      let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else {
                    return Location(checkout: path, root: path)
                }
                let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                let gitDir = target.hasPrefix("/") ? target : url.appendingPathComponent(target).standardizedFileURL.path
                guard let range = gitDir.range(of: "/.git/worktrees/") else { return Location(checkout: path, root: path) }
                return Location(checkout: path, root: String(gitDir[..<range.lowerBound]))
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == path { return nil }
            url = parent
        }
        return nil
    }
}
