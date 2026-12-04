import XCTest

/// Pull request reads that come in together go out as one GraphQL request per account, at most 20 per request.
final class GitHubSnapshotBatcherTests: XCTestCase {
    private actor Sent {
        var bodies: [(variables: [String: Any], token: String)] = []
        func add(_ body: Data, _ token: String) {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            bodies.append(((object?["variables"] as? [String: Any]) ?? [:], token))
        }
        var count: Int { bodies.count }
        var tokens: [String] { bodies.map(\.token) }
        var sizes: [Int] { bodies.map { $0.variables.count / 3 } }
    }

    private static func pull(_ title: String) -> [String: Any] {
        ["pullRequest": ["title": title, "state": "OPEN", "merged": false, "isDraft": false, "mergeable": "MERGEABLE",
                         "mergeStateStatus": "CLEAN", "baseRefName": "main"] as [String: Any]]
    }

    func testReadsTogetherGoOutAsOneRequestPerAccount() async {
        let sent = Sent()
        let batcher = GitHubSnapshotBatcher(window: .milliseconds(50)) { body, token in
            await sent.add(body, token)
            let variables = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["variables"] as? [String: Any] ?? [:]
            var data: [String: Any] = [:]
            for index in 0..<(variables.count / 3) {
                // Number 404 is one this account cannot see.
                if variables["k\(index)"] as? Int == 404 { data["p\(index)"] = NSNull() }
                else { data["p\(index)"] = Self.pull("PR \(variables["k\(index)"] ?? "?")") }
            }
            return ["data": data]
        }
        async let a = batcher.snapshot(repo: "o/r", number: 1, token: "t1")
        async let b = batcher.snapshot(repo: "o/r", number: 2, token: "t1")
        async let same = batcher.snapshot(repo: "O/R", number: 1, token: "t1")
        async let hidden = batcher.snapshot(repo: "o/r", number: 404, token: "t1")
        async let other = batcher.snapshot(repo: "o/r", number: 3, token: "t2")
        let answers = await [a, b, same, hidden, other]

        guard case .snapshot(let first) = answers[0], case .snapshot(let second) = answers[1] else { return XCTFail("\(answers)") }
        XCTAssertEqual(first.title, "PR 1")
        XCTAssertEqual(second.title, "PR 2")
        XCTAssertEqual(answers[2], answers[0], "the same pull request asked twice is read once")
        XCTAssertEqual(answers[3], .missing)
        let requests = await sent.count
        XCTAssertEqual(requests, 2, "one request per account")
        let sizes = await sent.sizes
        XCTAssertEqual(sizes.sorted(), [1, 3])
    }

    func testLongListsAreSplitAndFailuresFallBack() async {
        let sent = Sent()
        let batcher = GitHubSnapshotBatcher(window: .milliseconds(50)) { body, token in
            await sent.add(body, token)
            return nil
        }
        let answers = await withTaskGroup(of: GitHubSnapshotBatcher.Answer.self) { group in
            for number in 1...25 { group.addTask { await batcher.snapshot(repo: "o/r", number: number, token: "t") } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(answers.count, 25)
        XCTAssertTrue(answers.allSatisfy { $0 == .failed }, "a failed request sends every read to REST")
        let sizes = await sent.sizes
        XCTAssertEqual(sizes.sorted(), [5, 20])
    }

    func testBatchQueryNamesEachPullRequestUnderItsOwnAlias() throws {
        let body = try XCTUnwrap(GitHubPullRequestSnapshotQuery.batchBody([("a/b", 1), ("no-owner", 2), ("c/d", 3)]))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let query = try XCTUnwrap(object["query"] as? String)
        XCTAssertTrue(query.contains("p0: repository(owner: $o0"))
        XCTAssertFalse(query.contains("p1:"), "a name without an owner is left out")
        XCTAssertTrue(query.contains("p2: repository(owner: $o2"))
        XCTAssertTrue(query.contains("fragment nookSnapshot on PullRequest"))
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["o2"] as? String, "c")
        XCTAssertEqual(variables["k2"] as? Int, 3)
    }

    /// Answers both kinds of request: a fingerprint query (scalars and counts) or a full one.
    private actor FakeGitHub {
        var updated: [Int: String] = [:]
        /// Check runs per state, by pull request.
        var checks: [Int: [String: Int]] = [:]
        var fingerprintRequests = 0
        var fullRequests: [[Int]] = []
        func set(_ number: Int, updated: String, checks: [String: Int] = ["SUCCESS": 2]) {
            self.updated[number] = updated
            self.checks[number] = checks
        }
        func answer(_ body: Data) -> [String: Any] {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let query = (object["query"] as? String) ?? ""
            let variables = (object["variables"] as? [String: Any]) ?? [:]
            let fingerprintOnly = !query.contains("fragment nookSnapshot")
            var data: [String: Any] = [:]
            var numbers: [Int] = []
            for index in 0..<(variables.count / 3) {
                guard let number = variables["k\(index)"] as? Int else { continue }
                numbers.append(number)
                let counts = (checks[number] ?? [:]).map { ["state": $0.key, "count": $0.value] as [String: Any] }
                let running = (checks[number]?["IN_PROGRESS"] ?? 0) > 0
                let rollup: [String: Any] = ["state": running ? "PENDING" : "SUCCESS",
                                             "checkCounts": ["checkRunCountsByState": counts, "statusContextCountsByState": []]]
                var pull: [String: Any] = ["state": "OPEN", "merged": false, "isDraft": false, "mergeable": "MERGEABLE",
                                           "mergeStateStatus": "CLEAN", "updatedAt": updated[number] ?? "",
                                           "headRefOid": "abc", "commentCount": ["totalCount": 0],
                                           "reviewCount": ["totalCount": 0], "threadCount": ["totalCount": 0],
                                           "commits": ["nodes": [["commit": ["statusCheckRollup": rollup]]]]]
                if !fingerprintOnly { pull["title"] = "PR \(number) at \(updated[number] ?? "")" }
                data["p\(index)"] = ["pullRequest": pull]
            }
            if fingerprintOnly { fingerprintRequests += 1 } else { fullRequests.append(numbers.sorted()) }
            return ["data": data]
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    private func title(_ answer: GitHubSnapshotBatcher.Answer) -> String? {
        if case .snapshot(let snapshot) = answer { return snapshot.title }
        return nil
    }

    func testUnchangedFingerprintsSkipTheFullRead() async {
        let github = FakeGitHub()
        let clock = Clock()
        let batcher = GitHubSnapshotBatcher(window: .milliseconds(20), now: { clock.now }) { body, _ in await github.answer(body) }
        await github.set(1, updated: "t1")
        await github.set(2, updated: "t1")

        // First look: nothing to compare with, so no fingerprint request, one full read of both.
        async let a = batcher.snapshot(repo: "o/r", number: 1, token: "t")
        async let b = batcher.snapshot(repo: "o/r", number: 2, token: "t")
        let first = await [a, b]
        XCTAssertEqual(first.map(title), ["PR 1 at t1", "PR 2 at t1"])
        var fingerprints = await github.fingerprintRequests
        XCTAssertEqual(fingerprints, 0)

        // Number 2 got a comment: only it is read in full.
        await github.set(2, updated: "t2")
        clock.advance(60)
        async let c = batcher.snapshot(repo: "o/r", number: 1, token: "t")
        async let d = batcher.snapshot(repo: "o/r", number: 2, token: "t")
        let second = await [c, d]
        XCTAssertEqual(second.map(title), ["PR 1 at t1", "PR 2 at t2"])
        fingerprints = await github.fingerprintRequests
        XCTAssertEqual(fingerprints, 1)
        var full = await github.fullRequests
        XCTAssertEqual(full, [[1, 2], [2]])

        // Nothing changed: the fingerprint request is the only one.
        clock.advance(60)
        async let e = batcher.snapshot(repo: "o/r", number: 1, token: "t")
        async let f = batcher.snapshot(repo: "o/r", number: 2, token: "t")
        let third = await [e, f]
        XCTAssertEqual(third.map(title), ["PR 1 at t1", "PR 2 at t2"])
        full = await github.fullRequests
        XCTAssertEqual(full.count, 2, "no full read when no fingerprint moved")
        let skipped = await batcher.skippedFullReads
        XCTAssertEqual(skipped, 3)
    }

    func testACheckThatFailsWhileOthersRunIsSeenAndOldReadsAreReadInFull() async {
        let github = FakeGitHub()
        let clock = Clock()
        let batcher = GitHubSnapshotBatcher(window: .milliseconds(20), maxAge: 300, now: { clock.now }) { body, _ in
            await github.answer(body)
        }
        await github.set(1, updated: "t1", checks: ["IN_PROGRESS": 3])
        _ = await batcher.snapshot(repo: "o/r", number: 1, token: "t")
        clock.advance(10)
        // Still running, nothing moved: the fingerprint answers.
        _ = await batcher.snapshot(repo: "o/r", number: 1, token: "t")
        var full = await github.fullRequests
        XCTAssertEqual(full, [[1]])
        // One check failed while two still run: the rollup still says PENDING, the counts do not.
        await github.set(1, updated: "t1", checks: ["IN_PROGRESS": 2, "FAILURE": 1])
        clock.advance(10)
        _ = await batcher.snapshot(repo: "o/r", number: 1, token: "t")
        full = await github.fullRequests
        XCTAssertEqual(full, [[1], [1]])
        // An unchanged one is read in full again once its read is older than maxAge, without asking its fingerprint.
        clock.advance(400)
        _ = await batcher.snapshot(repo: "o/r", number: 1, token: "t")
        full = await github.fullRequests
        XCTAssertEqual(full, [[1], [1], [1]])
        let fingerprints = await github.fingerprintRequests
        XCTAssertEqual(fingerprints, 2)
    }

    func testFingerprintReadsCountsNotLists() throws {
        let body = try XCTUnwrap(GitHubPullRequestSnapshotQuery.fingerprintBody([("a/b", 1)]))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let query = try XCTUnwrap(object["query"] as? String)
        XCTAssertTrue(query.contains("...nookFingerprint"))
        XCTAssertFalse(query.contains("fragment nookSnapshot"))
        XCTAssertFalse(query.contains("body"), "no comment or review text in the cheap read")
        XCTAssertTrue(query.contains("checkRunCountsByState"))
        // The full read spreads the fingerprint (aliased where its fields take other arguments), so it leaves one behind.
        let full = try XCTUnwrap(GitHubPullRequestSnapshotQuery.batchBody([("a/b", 1)]))
        let fullQuery = try XCTUnwrap((try JSONSerialization.jsonObject(with: full) as? [String: Any])?["query"] as? String)
        XCTAssertTrue(fullQuery.contains("...nookFingerprint"))
        XCTAssertTrue(fullQuery.contains("fragment nookFingerprint on PullRequest"))
        XCTAssertTrue(fullQuery.contains("commentCount: comments"))
        // The same counts in another order are the same fingerprint.
        func pull(_ counts: [[String: Any]]) -> [String: Any] {
            ["updatedAt": "t", "commits": ["nodes": [["commit": ["statusCheckRollup": ["checkCounts": ["checkRunCountsByState": counts]]]]]]]
        }
        let a = GitHubPullRequestSnapshotQuery.fingerprint(pull: pull([["state": "SUCCESS", "count": 1], ["state": "FAILURE", "count": 2]]))
        let b = GitHubPullRequestSnapshotQuery.fingerprint(pull: pull([["state": "FAILURE", "count": 2], ["state": "SUCCESS", "count": 1]]))
        XCTAssertEqual(a, b)
        XCTAssertNil(GitHubPullRequestSnapshotQuery.fingerprint(pull: [:]), "no updatedAt: nothing safe to compare")
    }

    func testBadgesWakeOnTheSameBeat() {
        let now = Date(timeIntervalSince1970: 1_000.3)
        XCTAssertEqual(PullRequestStatusStore.aligned(30, now: now), 39.7, accuracy: 0.001)
        XCTAssertEqual(PullRequestStatusStore.aligned(30, now: Date(timeIntervalSince1970: 1_007)), 33, accuracy: 0.001)
        XCTAssertEqual(PullRequestStatusStore.aligned(0, now: now), 0)
    }
}
