import XCTest

final class SessionRelocationTests: XCTestCase {
    private func run(project: String, folder: String? = nil, repo: String? = nil, worktree: String? = nil) -> WorkspaceRun {
        WorkspaceRun(id: UUID(), title: "t", task: "t", provider: .claude, profileID: "p", model: "", resolvedModel: nil,
                     mode: .agent, permission: .acceptEdits, isolation: .folder, projectPath: project,
                     workingDirectory: folder ?? project, repoRoot: repo, branch: nil, baseBranch: nil, worktreePath: worktree,
                     instructions: "", status: .completed, statusDetail: nil, providerSessionID: nil, createdAt: Date(),
                     updatedAt: Date(), archived: false, usage: RunUsage(), turnStartedAt: nil, reviewedAt: nil,
                     lastChangeAt: nil, changedFiles: nil)
    }

    func testRebasedOnlyTouchesTheFolderAndWhatIsInsideIt() {
        XCTAssertEqual(SessionRelocation.rebased("/code/app", from: "/code/app", to: "/work/app"), "/work/app")
        XCTAssertEqual(SessionRelocation.rebased("/code/app/sub/dir", from: "/code/app/", to: "/work/app"), "/work/app/sub/dir")
        XCTAssertNil(SessionRelocation.rebased("/code/application", from: "/code/app", to: "/work/app"), "a sibling with a longer name")
        XCTAssertNil(SessionRelocation.rebased("/elsewhere", from: "/code/app", to: "/work/app"))
        XCTAssertNil(SessionRelocation.rebased("/code/app", from: "/code/app", to: "/code/app"), "nothing moved")
        XCTAssertNil(SessionRelocation.rebased("", from: "/code/app", to: "/work/app"))
        XCTAssertEqual(SessionRelocation.rebased(["/code/app", "/work/app", "/other", "/code/app/x"], from: "/code/app", to: "/work/app"),
                       ["/work/app", "/other", "/work/app/x"], "each path once, in order")
    }

    func testRelinkingPointsEveryFolderOfTheSessionAtTheNewPlace() {
        var session = run(project: "/code/app", folder: "/code/app/packages/web", repo: "/code/app")
        session.extraProjects = ["/code/app/docs", "/other"]
        session.otherProjects = ["/code/app"]
        let relinked = SessionRelocation.relinked(session, from: "/code/app", to: "/Users/me/app")
        XCTAssertEqual(relinked?.projectPath, "/Users/me/app")
        XCTAssertEqual(relinked?.workingDirectory, "/Users/me/app/packages/web")
        XCTAssertEqual(relinked?.repoRoot, "/Users/me/app")
        XCTAssertEqual(relinked?.extraProjects, ["/Users/me/app/docs", "/other"])
        XCTAssertEqual(relinked?.otherProjects, ["/Users/me/app"])
        XCTAssertEqual(relinked?.id, session.id)
        // A session in another folder is left alone, as is one on another machine.
        XCTAssertNil(SessionRelocation.relinked(run(project: "/elsewhere"), from: "/code/app", to: "/Users/me/app"))
        var remote = session
        remote.remote = RemoteTarget(machine: RemoteMachine(name: "box", host: "box"), directory: "/code/app")
        XCTAssertNil(SessionRelocation.relinked(remote, from: "/code/app", to: "/Users/me/app"))
    }

    func testMovingChangesOnlyTheProject() {
        let session = run(project: "/code/app", folder: "/code/app/.nook/worktrees/x", worktree: "/code/app/.nook/worktrees/x")
        let moved = SessionRelocation.moved(session, toProject: "/code/site/")
        XCTAssertEqual(moved?.projectPath, "/code/site")
        XCTAssertEqual(moved?.workingDirectory, session.workingDirectory, "the agent keeps its folder")
        XCTAssertEqual(moved?.worktreePath, session.worktreePath)
        XCTAssertNil(SessionRelocation.moved(session, toProject: "/code/app/"), "already there")
        XCTAssertNil(SessionRelocation.moved(session, toProject: "  "))
    }

    func testMoveTargetsLeaveOutTheCurrentProjectAndRepeats() {
        XCTAssertEqual(SessionRelocation.targets(["/a", "/b/", "/a", "", "/c", "/b"], current: "/c"), ["/a", "/b"])
    }

    func testTheFolderToLocateIsTheProjectWhenTheSessionWorksInsideIt() {
        XCTAssertEqual(SessionRelocation.missingRoot(run(project: "/code/app", folder: "/code/app/web")), "/code/app")
        XCTAssertEqual(SessionRelocation.missingRoot(run(project: "/code/app")), "/code/app")
        XCTAssertEqual(SessionRelocation.missingRoot(run(project: "/code/app", folder: "/tmp/scratch")), "/tmp/scratch")
    }

    func testProjectSettingsFollowTheFolderAndKeepWhatTheNewPlaceHas() {
        var overrides = ProjectOverrides()
        overrides.byProject["/code/app"] = ["name": .string("App"), "icon": .string("a")]
        overrides.byProject["/code/app/web"] = ["name": .string("Web")]
        overrides.byProject["/work/app"] = ["icon": .string("mine")]
        overrides.byProject["/other"] = ["name": .string("Other")]
        let relinked = overrides.relinked(from: "/code/app", to: "/work/app")
        XCTAssertNil(relinked.byProject["/code/app"])
        XCTAssertEqual(relinked.byProject["/work/app"], ["name": .string("App"), "icon": .string("mine")])
        XCTAssertEqual(relinked.byProject["/work/app/web"], ["name": .string("Web")])
        XCTAssertEqual(relinked.byProject["/other"], ["name": .string("Other")])
    }
}
