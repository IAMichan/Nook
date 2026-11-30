import XCTest

/// The git step and the scheduled tasks on the phone (`CompanionGit.swift`, `CompanionTasks.swift`): which step the Mac
/// takes, when a push asks first, and the order the task list reads in.
final class CompanionWorkTests: XCTestCase {
    private func step(_ id: String, pushes: Bool = true, startsBranch: Bool = false) -> GitQuickDigest.Step {
        GitQuickDigest.Step(id: id, label: id, pushes: pushes, startsBranch: startsBranch)
    }

    func testOnlyAnOfferedStepIsTaken() {
        let digest = GitQuickDigest(steps: [step("commitPush")], branch: "fix/relay")
        XCTAssertTrue(digest.allows("commitPush", confirmed: false))
        XCTAssertFalse(digest.allows("push", confirmed: true), "a step the Mac did not offer")
    }

    func testNothingStartsWhileAStepRuns() {
        var digest = GitQuickDigest(steps: [step("commitPush")], branch: "fix/relay")
        digest.progress = "Pushing…"
        XCTAssertFalse(digest.allows("commitPush", confirmed: true))
    }

    func testPushingToTheDefaultBranchAsksFirst() {
        let digest = GitQuickDigest(steps: [step("commitPush"), step("branchCommitPushPR", startsBranch: true), step("commit", pushes: false)],
                                    branch: "main", defaultBranch: true)
        XCTAssertFalse(digest.allows("commitPush", confirmed: false))
        XCTAssertTrue(digest.allows("commitPush", confirmed: true))
        // A new branch never lands on the default one, and a commit pushes nothing: neither asks.
        XCTAssertTrue(digest.allows("branchCommitPushPR", confirmed: false))
        XCTAssertTrue(digest.allows("commit", confirmed: false))
    }

    func testEveryGitStepTravelsByName() {
        let all: [GitQuickAction] = [.commit, .commitPush, .commitPushPR, .push, .pushPR, .createPR, .pull, .branchCommitPushPR, .branchPushPR]
        XCTAssertEqual(Set(all.map(\.wire)).count, all.count)
        for action in all { XCTAssertEqual(GitQuickAction(wire: action.wire), action) }
        XCTAssertNil(GitQuickAction(wire: "force"))
    }

    func testTasksReadRunningThenNextThenResting() {
        func task(_ id: String, next: Double?, enabled: Bool = true, running: Bool = false, done: Bool = false) -> ScheduledTaskDigest {
            ScheduledTaskDigest(id: id, title: id, prompt: "", schedule: "", target: .nook, enabled: enabled, running: running,
                                done: done, nextRun: next)
        }
        let order = ScheduledTaskOrder.sorted([task("later", next: 300), task("paused", next: nil, enabled: false),
                                               task("soon", next: 100), task("running", next: 900, running: true),
                                               task("done", next: nil, done: true)])
        XCTAssertEqual(order.active.map(\.id), ["running", "soon", "later"])
        XCTAssertEqual(order.resting.map(\.id), ["done", "paused"])
    }

    func testAnUnknownTargetFromANewerMacStaysReadable() throws {
        let json = #"{"id":"t","title":"x","prompt":"","schedule":"","target":"robot","enabled":true,"running":false,"done":false}"#
        let task = try JSONDecoder().decode(ScheduledTaskDigest.self, from: Data(json.utf8))
        XCTAssertEqual(task.target, .other)
    }

    func testNewOpsHaveAScope() {
        for op in [CompanionOp.git, .gitAct, .tasks, .taskAct] { XCTAssertNotNil(CompanionScopes.table[op], op.rawValue) }
        XCTAssertFalse(CompanionScopes.allows(.gitAct, granted: [.read]))
        XCTAssertTrue(CompanionScopes.allows(.git, granted: [.read]))
        XCTAssertFalse(CompanionScopes.allows(.taskAct, granted: [.read]))
    }
}
