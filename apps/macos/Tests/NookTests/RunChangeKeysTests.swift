import XCTest

final class RunChangeKeysTests: XCTestCase {
    private static func run(status: RunStatus, id: UUID = UUID()) -> WorkspaceRun {
        let now = Date()
        return WorkspaceRun(id: id, title: "t", task: "t", provider: .claude, profileID: "claude", model: "", mode: .agent,
                            permission: .ask, isolation: .folder, projectPath: "/tmp", workingDirectory: "/tmp", repoRoot: nil,
                            branch: nil, baseBranch: nil, worktreePath: nil, instructions: "", status: status, statusDetail: nil,
                            providerSessionID: nil, createdAt: now, updatedAt: now, archived: false, usage: RunUsage(),
                            turnStartedAt: now, reviewedAt: nil, lastChangeAt: nil, changedFiles: nil)
    }

    func testOnlyIdsAndStatusesCount() {
        let first = Self.run(status: .running)
        let second = Self.run(status: .completed)
        var later = first
        later.updatedAt = first.updatedAt.addingTimeInterval(5)
        later.title = "renamed"
        XCTAssertTrue(WorkspaceRun.sameStatuses([first, second], [later, second]), "another time or title is no news")
        XCTAssertTrue(WorkspaceRun.sameStatuses([], []))
    }

    func testAStatusOrderOrCountChangeCounts() {
        let first = Self.run(status: .running)
        let second = Self.run(status: .completed)
        var done = first
        done.status = .completed
        XCTAssertFalse(WorkspaceRun.sameStatuses([first, second], [done, second]))
        XCTAssertFalse(WorkspaceRun.sameStatuses([first, second], [second, first]))
        XCTAssertFalse(WorkspaceRun.sameStatuses([first], [first, second]))
        XCTAssertFalse(WorkspaceRun.sameStatuses([first], [Self.run(status: .running)]), "another session")
    }

    func testAskKeyComparesItsValues() {
        let id = UUID()
        let key = RunAskKey(id: id, status: .running, archived: false, approvals: 0, questions: 0)
        XCTAssertEqual(key, RunAskKey(id: id, status: .running, archived: false, approvals: 0, questions: 0))
        XCTAssertNotEqual(key, RunAskKey(id: id, status: .waitingApproval, archived: false, approvals: 1, questions: 0))
    }
}
