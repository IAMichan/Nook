import XCTest

/// The phone's issue list: what it needs to see it, what a phone without it gets, and what one answer carries.
final class CompanionIssuesTests: XCTestCase {
    private func digest(_ n: Int, state: String = "open", updated: Double) -> IssueDigest {
        IssueDigest(url: "https://github.com/o/r/issues/\(n)", source: "github", reference: "o/r#\(n)", container: "o/r",
                    title: "Issue \(n)", state: state, involvement: ["assigned"], updated: updated)
    }

    func testIssuesNeedReadAndAreLeftOutWithoutIt() {
        XCTAssertTrue(CompanionScopes.allows(.issues, granted: [.read]))
        XCTAssertFalse(CompanionScopes.allows(.issues, granted: [.operate]))
        let response = CompanionResponse(id: "x", ok: true, features: CompanionFeature.all, issues: [digest(1, updated: 1)])
        let redacted = CompanionScopes.redact(response, granted: [.operate])
        XCTAssertNil(redacted.issues)
        XCTAssertFalse(redacted.features?.contains(CompanionFeature.issues) ?? true)
        XCTAssertFalse(CommandReceipts.keeps(.issues))
    }

    func testTrimmedPutsOpenFirstNewestFirstEachOnce() {
        let list = [digest(1, state: "closed", updated: 9), digest(2, updated: 1), digest(3, updated: 5), digest(3, updated: 5)]
        XCTAssertEqual(IssueDigest.trimmed(list).map(\.reference), ["o/r#3", "o/r#2", "o/r#1"])
        XCTAssertEqual(IssueDigest.trimmed(list, limit: 1).count, 1)
    }

    func testDigestRoundTripsThroughJSON() throws {
        let original = digest(4, updated: 2)
        let decoded = try JSONDecoder().decode(IssueDigest.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }
}
