import XCTest

/// A session in a worktree gets a worktree of each other repository it works in, on the same branch.
final class SessionRepoWorktreesTests: XCTestCase {
    private let roots: [String: String] = [
        "/code/api": "/code/api",
        "/code/web/packages/ui": "/code/web",
        "/code/web": "/code/web",
        "/code/app/docs": "/code/app",
    ]

    private func plan(_ extras: [String], exists: Set<String> = []) -> [RepoWorktree] {
        SessionRepoWorktrees.plan(extras: extras, repoRoot: { self.roots[$0] }, ownRepo: "/code/app", slug: "fix-login",
                                  worktreeRoot: "/wt", exists: { exists.contains($0) })
    }

    func testOneWorktreePerRepositoryOutsideTheSessionsOwn() {
        let planned = plan(["/code/api", "/code/web/packages/ui", "/code/web", "/code/app/docs", "/tmp/notes"])
        XCTAssertEqual(planned, [
            RepoWorktree(repo: "/code/api", path: "/wt/api/fix-login"),
            RepoWorktree(repo: "/code/web", path: "/wt/web/fix-login"),
        ], "the session's own repository and a folder outside git get none; two folders of one repository share one")
    }

    func testTakenPathsGetANumber() {
        let planned = plan(["/code/api"], exists: ["/wt/api/fix-login"])
        XCTAssertEqual(planned.map(\.path), ["/wt/api/fix-login-2"])
    }

    func testAttachedFoldersMoveIntoTheirWorktree() {
        let planned = plan(["/code/api", "/code/web/packages/ui"])
        let moved = SessionRepoWorktrees.substituted(["/code/api", "/code/web/packages/ui", "/tmp/notes"], with: planned)
        XCTAssertEqual(moved, ["/wt/api/fix-login", "/wt/web/fix-login/packages/ui", "/tmp/notes"])
    }

    func testAFailedWorktreeGoesBackToTheMainCheckout() {
        let failed = RepoWorktree(repo: "/code/web", path: "/wt/web/fix-login")
        let restored = SessionRepoWorktrees.restored(["/wt/api/fix-login", "/wt/web/fix-login/packages/ui"], failed: failed)
        XCTAssertEqual(restored, ["/wt/api/fix-login", "/code/web/packages/ui"])
    }

    func testMoveOnlyReRootsWholePathComponents() {
        XCTAssertEqual(SessionRepoWorktrees.move("/code/web", from: "/code/web", to: "/wt/web"), "/wt/web")
        XCTAssertNil(SessionRepoWorktrees.move("/code/website", from: "/code/web", to: "/wt/web"), "a name that only starts the same")
    }

    func testOccupiedFoldersProtectTheExtraWorktrees() {
        var run = WorkspaceRun(id: UUID(), title: "t", task: "t", provider: .claude, profileID: "p", model: "", resolvedModel: nil,
                               mode: .agent, permission: .acceptEdits, isolation: .worktree, projectPath: "/code/app",
                               workingDirectory: "/wt/app/fix-login", repoRoot: "/code/app", branch: "fix-login", baseBranch: "main",
                               worktreePath: "/wt/app/fix-login", instructions: "", status: .completed, statusDetail: nil,
                               providerSessionID: nil, createdAt: Date(), updatedAt: Date(), archived: false, usage: RunUsage(),
                               turnStartedAt: nil, reviewedAt: nil, lastChangeAt: nil, changedFiles: nil)
        XCTAssertEqual(run.occupiedFolders, ["/wt/app/fix-login", "/wt/app/fix-login"])
        run.extraWorktrees = [RepoWorktree(repo: "/code/api", path: "/wt/api/fix-login")]
        XCTAssertEqual(run.occupiedFolders, ["/wt/app/fix-login", "/wt/app/fix-login", "/wt/api/fix-login"])
    }
}
