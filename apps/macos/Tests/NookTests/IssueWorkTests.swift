import XCTest

/// The shared part of the Issues page and of working on an issue: merging, filters, saved views, the newly assigned
/// notice, the session's prompt and branch, and the line its pull request carries.
final class IssueWorkTests: XCTestCase {
    private func issue(_ source: IssueSource = .github, number: Int? = 12, key: String = "#12", container: String = "IAMichan/nook",
                       title: String = "Fix the login crash", state: IssueState = .open, labels: [String] = [],
                       assignees: [String] = [], involvement: Set<IssueInvolvement> = [.assigned], updated: TimeInterval = 0,
                       host: String = "github.com", url: String? = nil) -> TrackedIssue {
        TrackedIssue(source: source, host: host, container: container, number: number, key: key, title: title, body: "Body",
                     state: state, labels: labels, assignees: assignees,
                     url: url ?? "https://\(host)/\(container)/issues/\(number ?? 0)",
                     updated: Date(timeIntervalSince1970: updated), involvement: involvement)
    }

    func testMergedKeepsEveryReasonAndTheNewestRead() {
        let old = issue(title: "Old title", involvement: [.assigned], updated: 10)
        let new = issue(title: "New title", involvement: [.mentioned], updated: 20)
        let other = issue(number: 13, key: "#13")
        let merged = TrackedIssue.merged([old, other, new])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].title, "New title")
        XCTAssertEqual(merged[0].involvement, [.assigned, .mentioned])
    }

    func testSortedPutsOpenFirstThenNewest() {
        let closed = issue(number: 1, key: "#1", state: .closed, updated: 100)
        let older = issue(number: 2, key: "#2", updated: 10)
        let newer = issue(number: 3, key: "#3", updated: 50)
        XCTAssertEqual(TrackedIssue.sorted([closed, older, newer]).map(\.number), [3, 2, 1])
    }

    func testFilterMatchesStateInvolvementSourceAndFacets() {
        let bug = issue(labels: ["bug"], assignees: ["ada"])
        let closed = issue(number: 2, key: "#2", state: .closed)
        let linear = issue(.linear, number: nil, key: "ENG-4", container: "ENG", title: "Billing", involvement: [.created],
                           host: "linear.app", url: "https://linear.app/a/issue/ENG-4")
        var filter = IssueFilter()
        XCTAssertFalse(filter.isActive)
        XCTAssertEqual(filter.apply([bug, closed, linear]).count, 2)
        filter.state = .all
        XCTAssertEqual(filter.apply([bug, closed, linear]).count, 3)
        filter.involvement = .created
        XCTAssertEqual(filter.apply([bug, closed, linear]).map(\.key), ["ENG-4"])
        filter = IssueFilter(label: "BUG")
        XCTAssertEqual(filter.apply([bug, closed, linear]).map(\.key), ["#12"])
        filter = IssueFilter(assignee: "ada")
        XCTAssertEqual(filter.apply([bug, linear]).count, 1)
        filter = IssueFilter(source: .linear)
        XCTAssertEqual(filter.apply([bug, linear]).map(\.key), ["ENG-4"])
        filter = IssueFilter(container: "iamichan/NOOK")
        XCTAssertEqual(filter.apply([bug, linear]).map(\.key), ["#12"])
        filter = IssueFilter(search: "login nook#12")
        XCTAssertEqual(filter.apply([bug, linear]).map(\.key), ["#12"])
        XCTAssertTrue(filter.isActive)
    }

    func testFacetsListEachValueOnce() {
        let facets = IssueFacets([issue(labels: ["bug", "UI"], assignees: ["ada"]), issue(number: 2, labels: ["Bug"], assignees: ["bob"]),
                                  issue(.jira, number: nil, key: "P-1", container: "P", host: "acme.atlassian.net", url: "https://acme.atlassian.net/browse/P-1")])
        XCTAssertEqual(facets.sources, [.github, .jira])
        XCTAssertEqual(facets.labels, ["bug", "UI"])
        XCTAssertEqual(facets.assignees, ["ada", "bob"])
        XCTAssertEqual(facets.containers, ["IAMichan/nook", "P"])
    }

    func testSavedViewsReplaceByNameAndRefuseEmptyNames() {
        var views = IssueSavedView.adding(IssueSavedView(name: " Bugs ", filter: IssueFilter(label: "bug")), to: [])
        XCTAssertEqual(views.map(\.name), ["Bugs"])
        views = IssueSavedView.adding(IssueSavedView(name: "bugs", filter: IssueFilter(label: "p1")), to: views)
        XCTAssertEqual(views.count, 1)
        XCTAssertEqual(views[0].filter.label, "p1")
        XCTAssertEqual(IssueSavedView.adding(IssueSavedView(name: "  ", filter: IssueFilter()), to: views), views)
    }

    func testGroupedByRepository() {
        let groups = IssueGroup.grouped([issue(container: "a/one", updated: 5), issue(number: 2, key: "#2", container: "b/two", updated: 9),
                                         issue(number: 3, key: "#3", container: "a/one", updated: 1)])
        XCTAssertEqual(groups.map(\.container), ["b/two", "a/one"])
        XCTAssertEqual(groups[1].issues.map(\.number), [12, 3])
    }

    // MARK: Newly assigned

    func testFirstReadOnlyLearnsThenNewAssignmentsAreNews() {
        let one = issue(number: 1, key: "#1"), two = issue(number: 2, key: "#2")
        let mentioned = issue(number: 3, key: "#3", involvement: [.mentioned])
        XCTAssertEqual(IssueAssignments.newlyAssigned([one], known: nil), [])
        let known = IssueAssignments.remembered([one], known: nil, failedSources: [])
        XCTAssertEqual(IssueAssignments.newlyAssigned([one, two, mentioned], known: known).map(\.number), [2])
        // Closed issues are no news.
        XCTAssertEqual(IssueAssignments.newlyAssigned([issue(number: 4, key: "#4", state: .closed)], known: known), [])
    }

    func testAFailedSourceKeepsWhatItHad() {
        let jira = issue(.jira, number: nil, key: "P-1", container: "P", host: "acme.atlassian.net", url: "https://acme.atlassian.net/browse/P-1")
        let github = issue()
        let known = IssueAssignments.remembered([jira, github], known: nil, failedSources: [])
        // Jira failed this time: its issue stays known, so it is not news when Jira answers again.
        let next = IssueAssignments.remembered([github], known: known, failedSources: [.jira])
        XCTAssertTrue(next.contains(jira.id))
        XCTAssertEqual(IssueAssignments.newlyAssigned([jira, github], known: next), [])
    }

    // MARK: Starting a session

    func testPromptCarriesTitleLinkAndDescription() {
        let prompt = IssueSessionStart.prompt(issue())
        XCTAssertTrue(prompt.hasPrefix("Work on this issue: Fix the login crash"))
        XCTAssertTrue(prompt.contains("GitHub IAMichan/nook#12: https://github.com/IAMichan/nook/issues/12"))
        XCTAssertTrue(prompt.contains("The issue's description:\n\nBody"))
    }

    func testBranchIsNamedAfterTheIssue() {
        let id = UUID(uuidString: "3FA2C0DE-0000-0000-0000-000000000000")!
        XCTAssertEqual(IssueSessionStart.branchName(issue(), id: id, prefix: "nook"), "nook/12-fix-login-crash-3fa2")
        let linear = issue(.linear, number: nil, key: "ENG-42", container: "ENG", title: "Billing page is slow")
        XCTAssertEqual(IssueSessionStart.branchName(linear, id: id, prefix: "team/me"), "team/me/eng-42-billing-page-slow-3fa2")
        // Still the shape an agent's rename recognizes.
        XCTAssertNotNil(WorktreeNaming.renamedBranch("nook/12-fix-login-crash-3fa2", slug: "login-crash"))
    }

    // MARK: The pull request's line

    func testClosingLinePerSource() {
        let github = IssueLink(issue())
        XCTAssertEqual(IssueClosingReference.line(for: github, host: "github.com", repository: "IAMichan/nook"), "Closes #12")
        XCTAssertEqual(IssueClosingReference.line(for: github, host: "github.com", repository: "IAMichan/other"), "Closes IAMichan/nook#12")
        XCTAssertEqual(IssueClosingReference.line(for: github, host: "gitlab.com", repository: "IAMichan/nook"),
                       "Related to https://github.com/IAMichan/nook/issues/12")
        let gitlab = IssueLink(issue(.gitlab, container: "group/app", host: "gitlab.com"))
        XCTAssertEqual(IssueClosingReference.line(for: gitlab, host: "gitlab.com", repository: "group/app"), "Closes #12")
        let linear = IssueLink(issue(.linear, number: nil, key: "ENG-42", container: "ENG"))
        XCTAssertEqual(IssueClosingReference.line(for: linear, host: "github.com", repository: "a/b"), "Fixes ENG-42")
        let jira = IssueLink(issue(.jira, number: nil, key: "PROJ-7", container: "PROJ"))
        XCTAssertEqual(IssueClosingReference.line(for: jira, host: "github.com", repository: "a/b"), "Resolves PROJ-7")
    }

    func testClosingLineGoesUnderRelatedIssuesOrAtTheEnd() {
        let link = IssueLink(issue())
        let template = "## Summary\n\nFixes it.\n\n## Related issues\n\nNone\n\n## Why\n\nBecause.\n\n## Testing\n\n- [x] Tests"
        let filled = IssueClosingReference.body(template, issue: link, host: "github.com", repository: "IAMichan/nook")
        XCTAssertEqual(filled, "## Summary\n\nFixes it.\n\n## Related issues\n\nCloses #12\n\n## Why\n\nBecause.\n\n## Testing\n\n- [x] Tests")
        let withOther = "## Related issues\n\nPart of #3\n\n## Why\n\nX"
        XCTAssertEqual(IssueClosingReference.body(withOther, issue: link, host: "github.com", repository: "IAMichan/nook"),
                       "## Related issues\n\nPart of #3\nCloses #12\n\n## Why\n\nX")
        XCTAssertEqual(IssueClosingReference.body("Plain description.\n", issue: link, host: "github.com", repository: "IAMichan/nook"),
                       "Plain description.\n\nCloses #12")
        XCTAssertEqual(IssueClosingReference.body("", issue: link, host: "github.com", repository: "IAMichan/nook"), "Closes #12")
    }

    func testClosingLineIsNotAddedTwice() {
        let link = IssueLink(issue())
        XCTAssertEqual(IssueClosingReference.body("Fixes #12 for real", issue: link, host: "github.com", repository: "IAMichan/nook"),
                       "Fixes #12 for real")
        let once = IssueClosingReference.body("Text", issue: link, host: "github.com", repository: "IAMichan/nook")
        XCTAssertEqual(IssueClosingReference.body(once, issue: link, host: "github.com", repository: "IAMichan/nook"), once)
        let jira = IssueLink(issue(.jira, number: nil, key: "PROJ-7", container: "PROJ"))
        XCTAssertEqual(IssueClosingReference.body("Implements PROJ-7", issue: jira, host: "github.com", repository: "a/b"), "Implements PROJ-7")
    }
}
