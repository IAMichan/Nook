import Foundation

// Moving a session to another project, and pointing a project whose folder moved at its new place ("Locate folder…").
// Foundation only, so the tests can use it; `WorkspaceManager+Relocation` applies it to the sessions and the settings.

enum SessionRelocation {
    /// `path` with `old` swapped for `new`, when it is `old` itself or lies inside it; nil for a path elsewhere. Compared
    /// without a trailing slash, so `/code/app/` and `/code/app` are the same folder, and `/code/application` is not
    /// inside `/code/app`.
    static func rebased(_ path: String, from old: String, to new: String) -> String? {
        let path = trimmed(path), old = trimmed(old), new = trimmed(new)
        guard !path.isEmpty, !old.isEmpty, !new.isEmpty, old != new else { return nil }
        if path == old { return new }
        guard path.hasPrefix(old + "/") else { return nil }
        return new + path.dropFirst(old.count)
    }

    /// The paths of a list (favorites, recent projects) re-rooted from `old` to `new`, in their order, each once.
    static func rebased(_ paths: [String], from old: String, to new: String) -> [String] {
        var out: [String] = []
        for path in paths {
            let moved = rebased(path, from: old, to: new) ?? path
            if !out.contains(moved) { out.append(moved) }
        }
        return out
    }

    /// A session on this Mac whose folders lie in `old`, with them pointed at `new`: its project, the folder it works in,
    /// its repository, its worktree and the projects added to it. Nil when none of them was in `old`, or for a session on
    /// another machine (its folders are paths there, not here).
    static func relinked(_ run: WorkspaceRun, from old: String, to new: String) -> WorkspaceRun? {
        guard !run.isRemote else { return nil }
        var copy = run
        copy.projectPath = rebased(run.projectPath, from: old, to: new) ?? run.projectPath
        copy.workingDirectory = rebased(run.workingDirectory, from: old, to: new) ?? run.workingDirectory
        copy.repoRoot = run.repoRoot.map { rebased($0, from: old, to: new) ?? $0 }
        copy.worktreePath = run.worktreePath.map { rebased($0, from: old, to: new) ?? $0 }
        copy.extraProjects = run.extraProjects.map { rebased($0, from: old, to: new) }
        copy.otherProjects = run.otherProjects.map { rebased($0, from: old, to: new) }
        return copy == run ? nil : copy
    }

    /// A session listed under another project: only the project it belongs to changes, so the agent keeps working in its
    /// own folder (or worktree) and its conversation goes on as it was. Nil when it is there already, for a session on
    /// another machine, or for an empty path.
    static func moved(_ run: WorkspaceRun, toProject path: String) -> WorkspaceRun? {
        let target = trimmed(path)
        guard !run.isRemote, !target.isEmpty, trimmed(run.projectPath) != target else { return nil }
        var copy = run
        copy.projectPath = target
        return copy
    }

    /// The folder "Locate folder…" asks for when a session's folder is gone: its project, when it works in its project's
    /// folder or below it (the whole project moved), else the folder it works in.
    static func missingRoot(_ run: WorkspaceRun) -> String {
        let project = trimmed(run.projectPath), folder = trimmed(run.workingDirectory)
        guard !project.isEmpty, folder == project || folder.hasPrefix(project + "/") else { return folder }
        return project
    }

    /// The projects a session can move to: the known project folders, without the one it is in, each once, in their order.
    static func targets(_ projects: [String], current: String) -> [String] {
        let here = trimmed(current)
        var out: [String] = []
        for project in projects.map(trimmed) where !project.isEmpty && project != here && !out.contains(project) {
            out.append(project)
        }
        return out
    }

    private static func trimmed(_ path: String) -> String {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count > 1 && clean.hasSuffix("/") ? String(clean.dropLast()) : clean
    }
}
