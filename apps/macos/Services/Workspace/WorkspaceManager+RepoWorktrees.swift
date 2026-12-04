import Foundation

/// The git side of multi-repo sessions in worktrees (`SessionRepoWorktrees`): each attached repository's worktree, made
/// on the session's branch from what that repository has checked out.
extension WorkspaceManager {
    /// Makes the session's worktrees of its other repositories, one repository at a time under its own lease. One that
    /// cannot be made (its branch name is taken there, the repository has no commits) leaves that repository on its main
    /// checkout, says so in the conversation, and does not stop the session.
    func makeRepoWorktrees(_ id: UUID, branch: String) async {
        guard let git = gitService, let planned = run(id)?.extraWorktrees, !planned.isEmpty else { return }
        // Retried after a failed start: the worktrees made the first time are kept.
        for worktree in planned where !FileManager.default.fileExists(atPath: worktree.path) {
            var problem: String?
            do {
                _ = try await FolderLease.shared.run(FolderLease.key(worktree.repo), priority: .userInitiated) {
                    try git.addWorktree(repo: worktree.repo, path: worktree.path, branch: branch, base: "HEAD", refreshBase: false)
                }
            } catch {
                problem = error.localizedDescription
            }
            guard run(id) != nil else { return }
            let name = Self.projectLabel(for: worktree.repo)
            if let problem {
                update(id) { run in
                    let kept = (run.extraWorktrees ?? []).filter { $0 != worktree }
                    run.extraWorktrees = kept.isEmpty ? nil : kept
                    let restored = SessionRepoWorktrees.restored(run.attachedProjects, failed: worktree)
                    run.extraProjects = restored.isEmpty ? nil : restored
                }
                append(id, RunEvent(kind: .error, text: tr("ws.event.repoWorktreeFailed", name, problem)))
            } else {
                append(id, RunEvent(kind: .system, text: tr("ws.event.repoWorktreeCreated", name, branch,
                                                            AgentPathFormat.tilde(worktree.path)),
                                    tool: "projects", detail: worktree.path))
            }
        }
        scheduleSave()
    }
}
