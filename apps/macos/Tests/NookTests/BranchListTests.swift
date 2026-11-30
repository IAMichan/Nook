import XCTest

final class BranchListTests: XCTestCase {
    func testAShortListShowsEveryBranch() {
        let branches = ["main", "feature/a", "feature/b"]
        XCTAssertEqual(BranchList.visible(branches, selected: "feature/b"), branches)
    }

    func testALongListIsCutToTheLimit() {
        let branches = (0..<1_400).map { "branch-\($0)" }
        let shown = BranchList.visible(branches, selected: "branch-3")
        XCTAssertEqual(shown.count, BranchList.rowLimit)
        XCTAssertEqual(shown, Array(branches.prefix(BranchList.rowLimit)))
    }

    func testTheChosenBranchStaysInTheListWhenItFallsPastTheLimit() {
        let branches = (0..<1_400).map { "branch-\($0)" }
        let shown = BranchList.visible(branches, selected: "branch-900")
        XCTAssertEqual(shown.count, BranchList.rowLimit)
        XCTAssertEqual(shown.last, "branch-900")
        XCTAssertEqual(shown.first, "branch-0")
    }

    func testAChosenBranchThatDoesNotMatchIsNotAdded() {
        let branches = (0..<100).map { "branch-\($0)" }
        let shown = BranchList.visible(branches, selected: "elsewhere")
        XCTAssertFalse(shown.contains("elsewhere"))
    }
}

extension BranchListTests {
    func testMatchesIgnoreCaseAndSpaces() {
        XCTAssertEqual(BranchList.matches(["main", "Feature/Login", "fix/x"], query: " login "), ["Feature/Login"])
        XCTAssertEqual(BranchList.matches(["main", "fix/x"], query: ""), ["main", "fix/x"])
    }
}
