import Foundation

/// A session's own worktree of one of its other repositories.
struct RepoWorktree: Codable, Equatable, Hashable, Sendable {
    /// The repository's main checkout (its root).
    var repo: String
    /// Where the session's worktree of it is.
    var path: String
}

/// Multi-repo sessions in worktrees: a session that runs in a worktree of its project and has other repositories
/// attached (`WorkspaceRun.extraProjects`) gets a worktree of each of them too, on the same branch, so the agent never
/// edits another repository's main checkout. Each worktree starts from what that repository has checked out (`HEAD`);
/// the agent reaches it through its own additional-directory grant (`ProviderCapabilities.additionalDirectories`), and the
/// session panel shows its branch, changes and pull requests in that folder's own section.
///
/// An attached folder inside a repository (a package of a monorepo) maps to the same place in that repository's worktree.
/// A folder in the session's own repository maps into the session's own worktree. Only folders whose worktree could not
/// be made stay on their main checkout (`restored`). Foundation only: the planning is tested on its own; the git work is
/// `WorkspaceManager.makeRepoWorktrees`.
enum SessionRepoWorktrees {
    /// Where each attached repository's worktree goes, one per repository however many of its folders are attached.
    /// - Parameters:
    ///   - extras: the attached folders, normalized.
    ///   - repoRoot: a folder's repository root; nil for a folder outside git.
    ///   - ownRepo: the session's own repository, which already has its worktree.
    ///   - slug: the session worktree's folder name (`WorktreeNaming.directorySlug`), reused so the folders read as one set.
    ///   - worktreeRoot: Nook's worktree folder (expanded).
    ///   - exists: whether a path is taken (on disk or by another session).
    static func plan(extras: [String], repoRoot: (String) -> String?, ownRepo: String?, slug: String,
                     worktreeRoot: String, exists: (String) -> Bool) -> [RepoWorktree] {
        var planned: [RepoWorktree] = []
        let own = ownRepo.map(SessionProjects.normalized)
        for extra in extras {
            guard let root = repoRoot(extra).map(SessionProjects.normalized), !root.isEmpty, root != own,
                  !planned.contains(where: { $0.repo == root }) else { continue }
            let taken = Set(planned.map(\.path))
            let path = WorktreeNaming.worktreePath(root: worktreeRoot, repoName: (root as NSString).lastPathComponent,
                                                   slug: slug, exists: { taken.contains($0) || exists($0) })
            planned.append(RepoWorktree(repo: root, path: path))
        }
        return planned
    }

    /// The attached folders with each one inside a planned repository (or the session's own) moved to the same place in
    /// its worktree. Folders outside git, or in a repository without a worktree, stay as they are.
    static func substituted(_ extras: [String], with worktrees: [RepoWorktree],
                            own: RepoWorktree? = nil) -> [String] {
        var result: [String] = []
        for extra in extras {
            let clean = SessionProjects.normalized(extra)
            let moved = ([own].compactMap { $0 } + worktrees).lazy.compactMap { move(clean, from: $0.repo, to: $0.path) }.first
            let path = moved ?? clean
            if !result.contains(path) { result.append(path) }
        }
        return result
    }

    /// The attached folders with a worktree that could not be made moved back to that repository's main checkout.
    static func restored(_ extras: [String], failed: RepoWorktree) -> [String] {
        var result: [String] = []
        for extra in extras {
            let path = move(SessionProjects.normalized(extra), from: failed.path, to: failed.repo) ?? extra
            if !result.contains(path) { result.append(path) }
        }
        return result
    }

    /// `path` re-rooted from `from` to `to`, when it is `from` or inside it.
    static func move(_ path: String, from: String, to: String) -> String? {
        let base = SessionProjects.normalized(from)
        guard !base.isEmpty else { return nil }
        if path == base { return SessionProjects.normalized(to) }
        guard path.hasPrefix(base + "/") else { return nil }
        return SessionProjects.normalized(to) + String(path.dropFirst(base.count))
    }
}
