import XCTest

@MainActor
final class PullRequestStatusTests: XCTestCase {
    func testKeyIgnoresTabsQueriesAndCase() {
        let a = PullRequestStatusStore.key(URL(string: "https://github.com/IAMichan/Nook/pull/797/files?w=1")!)
        let b = PullRequestStatusStore.key(URL(string: "https://github.com/iamichan/nook/pull/797/")!)
        XCTAssertEqual(a, "github.com/iamichan/nook/pull/797")
        XCTAssertEqual(a, b)
        XCTAssertEqual(PullRequestStatusStore.key(repo: "IAMichan/Nook", number: 797), a)
        XCTAssertEqual(PullRequestStatusStore.key(URL(string: "https://gitlab.com/g/r/-/merge_requests/4/diffs")!),
                       "gitlab.com/g/r/-/merge_requests/4")
        XCTAssertNil(PullRequestStatusStore.key(URL(string: "https://github.com/a/b")!))
    }

    func testNewestReadWinsAndKeepsKnownChecks() {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/1")!
        let now = Date()
        let snapshot = PullRequestSnapshot(state: "open", checks: "pending", failedChecks: [], reviews: [], comments: [], conflicted: true)
        store.record(url: url, snapshot: snapshot, at: now)
        XCTAssertEqual(store.status(url), PullRequestStatus(glyph: .conflict, checks: "pending"))
        // An older read (a sync round that started before) does not turn it back.
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 1, url: url.absoluteString)], at: now.addingTimeInterval(-5))
        XCTAssertEqual(store.status(url)?.glyph, .conflict)
        // A newer one without checks keeps the checks it knew.
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 1, url: url.absoluteString, state: .merged)], at: now.addingTimeInterval(5))
        XCTAssertEqual(store.status(url), PullRequestStatus(glyph: .merged, checks: "pending"))
    }

    /// The tray row of a pull request the branch sync has not named reads its title here; a read without one keeps it.
    func testReadsKeepTheTitle() {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/6")!
        let now = Date()
        var snapshot = PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [], comments: [])
        snapshot.title = "Fix the tray"
        store.record(url: url, snapshot: snapshot, at: now)
        XCTAssertEqual(store.status(url)?.title, "Fix the tray")
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 6, url: url.absoluteString, state: .merged)], at: now.addingTimeInterval(5))
        XCTAssertEqual(store.status(url)?.glyph, .merged)
        XCTAssertEqual(store.status(url)?.title, "Fix the tray")
        var renamed = PullRequestLink(host: .github, repository: "a/b", number: 6, url: url.absoluteString, state: .merged)
        renamed.title = "Fix the composer tray"
        store.record([renamed], at: now.addingTimeInterval(10))
        XCTAssertEqual(store.status(url)?.title, "Fix the composer tray")
    }

    func testKeptStatesShowBeforeTheFirstReadAndTheReadWins() {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/3")!
        store.seed([(url.absoluteString, .merged)])
        XCTAssertEqual(store.status(url)?.glyph, .merged, "a merged pull request is not open until its first read")
        // A copy that kept an older state does not turn it back, in either order.
        store.seed([(url.absoluteString, .open)])
        XCTAssertEqual(store.status(url)?.glyph, .merged)
        let other = URL(string: "https://github.com/a/b/pull/4")!
        store.seed([(other.absoluteString, .open), (other.absoluteString, .merged)])
        XCTAssertEqual(store.status(other)?.glyph, .merged)
        // A real read says more than what was kept: a reopened request turns open again, and stays so.
        store.record(key: PullRequestStatusStore.key(url), glyph: .open, checks: nil)
        XCTAssertEqual(store.status(url)?.glyph, .open)
        store.seed([(url.absoluteString, .merged)])
        XCTAssertEqual(store.status(url)?.glyph, .open)
    }

    func testKeptStatesStillGetTheirFirstRead() async {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/5")!
        store.seed([(url.absoluteString, .open)])
        store.fetch = { _ in PullRequestSnapshot(state: "merged", checks: "success", failedChecks: [], reviews: [], comments: [], conflicted: false) }
        await store.refresh(url)
        XCTAssertEqual(store.status(url), PullRequestStatus(glyph: .merged, checks: "success"))
    }

    func testBadgeLinksTakeTheNewestState() {
        let store = PullRequestStatusStore()
        let link = PullRequestLink(host: .github, repository: "a/b", number: 2, url: "https://github.com/a/b/pull/2")
        store.record(key: PullRequestStatusStore.key(repo: "a/b", number: 2), glyph: .conflict, checks: nil)
        XCTAssertEqual(PullRequestBadge.text(links: store.current([link]))?.glyph, .conflict)
    }

    func testMergeStatusAnswersWhetherItCanBeMerged() {
        func status(_ state: String, checks: String? = "", glyph: PullRequestBadge.Glyph = .open, auto: Bool = false) -> PullRequestMergeStatus {
            PullRequestMergeStatus(glyph: glyph, checks: checks, merge: PullRequestMergeFacts(state: state, autoMerge: auto, baseBranch: "main"))
        }
        XCTAssertEqual(status("clean"), .ready)
        XCTAssertEqual(status("clean", checks: "success"), .ready)
        XCTAssertEqual(status("behind"), .behind(base: "main"))
        XCTAssertEqual(status("blocked"), .blocked)
        XCTAssertEqual(status("blocked", checks: "failure"), .checksFailing, "the failing check is the reason worth naming")
        XCTAssertEqual(status("blocked", checks: "pending"), .checksRunning)
        XCTAssertEqual(status("unstable", checks: "pending"), .checksRunning)
        XCTAssertEqual(status("unstable"), .checksFailing)
        XCTAssertEqual(status("blocked", checks: "pending", auto: true), .autoMerge)
        XCTAssertEqual(status("unknown"), .open, "nothing known is never called ready")
        XCTAssertEqual(status("clean", glyph: .conflict), .conflict)
        XCTAssertEqual(status("clean", glyph: .draft), .draft)
        XCTAssertEqual(status("clean", checks: "failure", glyph: .merged), .merged)
        XCTAssertEqual(PullRequestMergeStatus(glyph: .open, checks: "failure", merge: nil), .checksFailing,
                       "failing checks show before a read has said how merging stands")
        XCTAssertEqual(PullRequestMergeStatus(glyph: .open, checks: "pending", merge: nil), .checksRunning)
        XCTAssertEqual(PullRequestMergeStatus(glyph: .open, checks: "success", merge: nil), .open)
        XCTAssertEqual(PullRequestMergeStatus(glyph: .open, checks: nil, merge: nil), .open)
    }

    /// The branch sync says only the state. It must not keep the checks from being read, or the tray above the composer
    /// never shows CI.
    func testTheBranchSyncDoesNotHoldBackTheChecksRead() async {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/6")!
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 6, url: url.absoluteString)], at: Date())
        store.fetch = { _ in PullRequestSnapshot(state: "open", checks: "failure", failedChecks: ["ci"], reviews: [], comments: [], conflicted: false) }
        await store.refresh(url, maxAge: 20)
        XCTAssertEqual(store.status(url)?.checks, "failure")
        // A read that knew the checks does count: the next one within `maxAge` waits.
        store.fetch = { _ in PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [], comments: [], conflicted: false) }
        await store.refresh(url, maxAge: 20)
        XCTAssertEqual(store.status(url)?.checks, "failure")
    }

    /// The tray above the composer read the checks; while that read ran, a branch sync round started and said the state.
    /// The checks read lands last but began first: its finished checks must still show, not the old "running".
    func testAChecksReadThatBeganBeforeTheBranchSyncStillCounts() {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/8")!
        let t0 = Date()
        store.record(url: url, snapshot: PullRequestSnapshot(state: "open", checks: "pending", failedChecks: [], reviews: [],
                                                             comments: [], conflicted: false), at: t0)
        XCTAssertEqual(store.status(url)?.mergeStatus, .checksRunning)
        // The sync round, newer, without checks.
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 8, url: url.absoluteString, title: "Fix")],
                     at: t0.addingTimeInterval(12))
        // The checks read that began at t0 + 10 lands now.
        store.record(url: url, snapshot: PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [],
                                                             comments: [], conflicted: false,
                                                             merge: PullRequestMergeFacts(state: "clean")),
                     at: t0.addingTimeInterval(10))
        XCTAssertEqual(store.status(url)?.checks, "success")
        XCTAssertEqual(store.status(url)?.mergeStatus, .ready)
        XCTAssertEqual(store.status(url)?.title, "Fix")
        // A newer state still wins over the older read's state: merged by the sync stays merged.
        store.record([PullRequestLink(host: .github, repository: "a/b", number: 8, url: url.absoluteString, state: .merged)],
                     at: t0.addingTimeInterval(20))
        store.record(url: url, snapshot: PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [],
                                                             comments: [], conflicted: false), at: t0.addingTimeInterval(15))
        XCTAssertEqual(store.status(url)?.glyph, .merged)
        // An older checks read than the last one changes nothing.
        store.record(url: url, snapshot: PullRequestSnapshot(state: "open", checks: "pending", failedChecks: [], reviews: [],
                                                             comments: [], conflicted: false), at: t0.addingTimeInterval(5))
        XCTAssertEqual(store.status(url)?.checks, "success")
    }

    /// The pull request page reads again when the shared status knows newer checks or a settled state, not for every
    /// difference it has no say in.
    func testThePageFollowsNewerChecksFromTheSharedStatus() {
        var detail = PullRequestDetail(repo: "acme/app", number: 1, title: "T", body: "", url: nil, author: "ada", state: .open,
                                       baseBranch: "main", headBranch: "f", headSHA: "a", additions: 0, deletions: 0,
                                       changedFiles: 0, created: nil, updated: nil, mergeable: true, mergeState: "clean")
        detail.checks = [PullRequestCheck(name: "ci", outcome: .pending, detail: "in_progress", url: nil)]
        XCTAssertTrue(PullRequestStatus(glyph: .open, checks: "success").differs(from: detail))
        XCTAssertFalse(PullRequestStatus(glyph: .open, checks: "pending").differs(from: detail))
        XCTAssertFalse(PullRequestStatus(glyph: .open, checks: nil).differs(from: detail))
        XCTAssertTrue(PullRequestStatus(glyph: .merged, checks: "pending").differs(from: detail))
    }

    func testAReadWithoutMergeFactsKeepsTheLastOnes() {
        let store = PullRequestStatusStore()
        let url = URL(string: "https://github.com/a/b/pull/3")!
        let key = PullRequestStatusStore.key(url)
        store.record(key: key, glyph: .open, checks: "success", merge: PullRequestMergeFacts(state: "clean"))
        store.record(key: key, glyph: .open, checks: nil)
        XCTAssertEqual(store.status(url)?.mergeStatus, .ready)
    }

    /// The session panel's pull request row reads its checks from here, so it says what the tray above the composer says.
    func testTheChecksAsAListRowHoldsThem() {
        XCTAssertEqual(PullRequestStatus(glyph: .open, checks: "success").ci, .passing)
        XCTAssertEqual(PullRequestStatus(glyph: .open, checks: "failure").ci, .failing)
        XCTAssertEqual(PullRequestStatus(glyph: .open, checks: "pending").ci, .pending)
        XCTAssertEqual(PullRequestStatus(glyph: .open, checks: "").ci, .unknown)
        XCTAssertNil(PullRequestStatus(glyph: .open, checks: nil).ci, "no read yet: the row keeps the list's checks")
    }

    /// The tray above the composer reads sooner while the request is about to change, so it never lags behind a click.
    func testAShownPullRequestReadsSoonerWhileItIsAboutToChange() {
        let plan = EnergyPlan.fullSpeed
        let clean = PullRequestMergeFacts(state: "clean")
        XCTAssertEqual(PullRequestStatusStore.followInterval(nil, plan: plan), 10, "no read yet")
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .open, checks: "pending", merge: clean), plan: plan), 10)
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .open, checks: "success", merge: PullRequestMergeFacts(state: "unknown")), plan: plan), 10,
                       "GitHub still works out whether it merges")
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .open, checks: "success", merge: nil), plan: plan), 10)
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .open, checks: "success", merge: clean), plan: plan), 30)
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .merged, checks: nil), plan: plan), 900)
        XCTAssertEqual(PullRequestStatusStore.followInterval(PullRequestStatus(glyph: .closed, checks: "pending"), plan: plan), 900)
    }

    func testAFollowerReadsAtOnceWhenYouAreBackOrATurnEnds() {
        XCTAssertFalse(PullRequestStatusStore.readEarly(wasIdle: false, isIdle: false, wakesBefore: 1, wakesNow: 1))
        XCTAssertTrue(PullRequestStatusStore.readEarly(wasIdle: true, isIdle: false, wakesBefore: 1, wakesNow: 1), "back at the Mac")
        XCTAssertFalse(PullRequestStatusStore.readEarly(wasIdle: false, isIdle: true, wakesBefore: 1, wakesNow: 1))
        XCTAssertTrue(PullRequestStatusStore.readEarly(wasIdle: false, isIdle: false, wakesBefore: 1, wakesNow: 2), "a turn ended")
        let store = PullRequestStatusStore()
        let before = store.wakeCount
        store.wakeFollowers()
        XCTAssertNotEqual(store.wakeCount, before)
    }

    func testKeyIgnoresWwwPrefix() {
        let plain = PullRequestStatusStore.key(URL(string: "https://github.com/acme/app/pull/12")!)
        let www = PullRequestStatusStore.key(URL(string: "https://www.github.com/acme/app/pull/12")!)
        XCTAssertEqual(plain, "github.com/acme/app/pull/12")
        XCTAssertEqual(www, plain)
    }

    func testRenamedRepositoryRedirectUnifiesStatusesAndCanonicalURL() {
        let store = PullRequestStatusStore()
        var aliasCallbacks = 0
        store.onAliasRecorded = { aliasCallbacks += 1 }
        let oldURL = URL(string: "https://github.com/InfarisHQ/pulse/pull/4655")!
        let newURL = URL(string: "https://github.com/InfarisHQ/monorepo/pull/4655")!
        let t0 = Date(timeIntervalSince1970: 1_000)

        let ready = PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [], comments: [],
                                        merge: PullRequestMergeFacts(state: "clean"))
        store.record(url: oldURL, snapshot: ready, at: t0)
        XCTAssertEqual(store.status(oldURL)?.mergeStatus, .ready)

        var merged = PullRequestSnapshot(state: "merged", checks: "success", failedChecks: [], reviews: [], comments: [])
        merged.url = newURL
        store.record(url: oldURL, snapshot: merged, at: t0.addingTimeInterval(10))

        XCTAssertEqual(aliasCallbacks, 1)
        XCTAssertEqual(store.repoAliases["github/infarishq/pulse"], "github/infarishq/monorepo")
        XCTAssertEqual(store.canonicalRepository(host: .github, repository: "InfarisHQ/pulse"), "InfarisHQ/monorepo")
        XCTAssertEqual(store.canonicalURL(oldURL), newURL)
        XCTAssertEqual(store.status(oldURL)?.glyph, .merged)
        XCTAssertEqual(store.status(newURL)?.glyph, .merged)
        XCTAssertEqual(store.statuses.count, 1)

        // Repeating or reversing the alias neither duplicates callbacks nor creates a cycle.
        store.recordAlias(from: oldURL, to: newURL)
        store.recordAlias(from: newURL, to: oldURL)
        XCTAssertEqual(aliasCallbacks, 1)
        XCTAssertEqual(store.canonicalURL(oldURL), newURL)
        XCTAssertEqual(store.canonicalURL(newURL), newURL)
    }

    func testRenamedRepositoryLearnedFromBranchLinksMigratesExistingStatuses() {
        let store = PullRequestStatusStore()
        let oldURL = URL(string: "https://github.com/InfarisHQ/pulse/pull/4655")!
        let newURL = URL(string: "https://github.com/InfarisHQ/monorepo/pull/4655")!
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Two statuses recorded before the rename was known, disagreeing on state.
        store.record(url: oldURL,
                     snapshot: PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [], comments: [],
                                                   merge: PullRequestMergeFacts(state: "clean")),
                     at: t0)
        store.record(url: newURL,
                     snapshot: PullRequestSnapshot(state: "merged", checks: "success", failedChecks: [], reviews: [], comments: []),
                     at: t0.addingTimeInterval(5))
        XCTAssertEqual(store.statuses.count, 2)

        // Branch sync delivers a link whose remote repository has the old name and whose URL has the canonical name.
        let link = PullRequestLink(host: .github, repository: "InfarisHQ/pulse", number: 4655,
                                   url: newURL.absoluteString, state: .merged)
        store.record([link], at: t0.addingTimeInterval(6))

        XCTAssertEqual(store.statuses.count, 1)
        XCTAssertEqual(store.status(oldURL)?.glyph, .merged)
        XCTAssertEqual(store.status(newURL)?.glyph, .merged)
    }

    func testAliasMigrationKeepsNewerStatusFromOldKey() {
        let store = PullRequestStatusStore()
        let oldURL = URL(string: "https://github.com/InfarisHQ/pulse/pull/4655")!
        let newURL = URL(string: "https://github.com/InfarisHQ/monorepo/pull/4655")!
        let t0 = Date(timeIntervalSince1970: 1_000)

        store.record(url: newURL,
                     snapshot: PullRequestSnapshot(state: "open", checks: "success", failedChecks: [], reviews: [], comments: [],
                                                   merge: PullRequestMergeFacts(state: "clean")),
                     at: t0)
        store.record(url: oldURL,
                     snapshot: PullRequestSnapshot(state: "merged", checks: "success", failedChecks: [], reviews: [], comments: []),
                     at: t0.addingTimeInterval(10))
        store.recordAlias(from: oldURL, to: newURL)

        XCTAssertEqual(store.statuses.count, 1)
        XCTAssertEqual(store.status(oldURL)?.glyph, .merged)
        XCTAssertEqual(store.status(newURL)?.glyph, .merged)
    }
}
