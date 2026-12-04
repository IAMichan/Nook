import Foundation

// Moving a session to another project, and "Locate folder…" for a project whose folder moved (`SessionRelocation`).

extension WorkspaceManager {
    /// Lists the session under another project. The agent keeps working in its own folder, so a running session can move
    /// too; the session list groups it under `project` from now on.
    func moveSession(_ id: UUID, toProject project: String) {
        guard let run = run(id), let moved = SessionRelocation.moved(run, toProject: project) else { return }
        update(id) { $0.projectPath = moved.projectPath }
        settings.rememberProject(moved.projectPath)
    }

    /// The projects a session can move to: the ones you set something for, your favorites and the recent ones, without its
    /// own. Folders that are gone are left out, as are archived projects.
    func moveTargets(for id: UUID) -> [String] {
        guard let run = run(id), !run.isRemote else { return [] }
        let known = settings.favoriteProjects + settings.recentProjects + settings.projectOverrides.projects
        return SessionRelocation.targets(known, current: run.projectPath)
            .filter { !settings.isArchivedProject($0) }
    }

    /// The session's folder is gone from this Mac (moved or renamed), as the last read of its git status found: its
    /// menus offer "Locate folder…". A session in a worktree of its own is left out; that worktree comes back by itself
    /// when the session goes on (`reopenWorktree`).
    func folderGone(_ id: UUID) -> Bool {
        guard let run = run(id), !run.isRemote, run.worktreePath == nil else { return false }
        return git[id]?.folderGone == true
    }

    /// "Locate folder…": the project's folder moved from `old` to `new`. Every session on this Mac with folders in it, and
    /// what Settings keeps per project (favorite, recent, its own settings), now point at the new place. Sessions at work
    /// are left as they are. Returns how many sessions moved along.
    @discardableResult
    func relinkProject(from old: String, to new: String) -> Int {
        var moved: [UUID] = []
        for run in runs where !run.status.isActive {
            guard let relinked = SessionRelocation.relinked(run, from: old, to: new) else { continue }
            update(run.id) {
                $0.projectPath = relinked.projectPath
                $0.workingDirectory = relinked.workingDirectory
                $0.repoRoot = relinked.repoRoot
                $0.worktreePath = relinked.worktreePath
                $0.extraProjects = relinked.extraProjects
                $0.otherProjects = relinked.otherProjects
            }
            moved.append(run.id)
        }
        settings.relinkProject(from: old, to: new)
        // Git is read again in the new place; a folder without git just drops its "folder gone".
        for id in moved {
            git[id] = nil
            refreshGit(id)
        }
        return moved.count
    }
}
