import XCTest

/// Each issue source's answer, from a fixture shaped like the real API's, into `TrackedIssue`s. No network.
final class IssueParsingTests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    // MARK: GitHub

    func testGitHubSearchQueriesEachInvolvement() {
        XCTAssertEqual(GitHubIssues.query(.assigned), "is:issue archived:false assignee:@me")
        XCTAssertEqual(GitHubIssues.query(.mentioned), "is:issue archived:false mentions:@me")
        XCTAssertEqual(GitHubIssues.query(.created), "is:issue archived:false author:@me")
        let path = GitHubIssues.path(.assigned)
        XCTAssertTrue(path.hasPrefix("/search/issues?q=is:issue%20archived:false%20assignee:@me"), path)
        XCTAssertTrue(path.contains("sort=updated"))
    }

    func testGitHubSearchSkipsPullRequestsAndReadsFields() throws {
        let fixture = """
        {"total_count": 2, "items": [
          {"number": 12, "title": "Crash on launch", "body": "Steps:\\n1. Open", "state": "open",
           "html_url": "https://github.com/IAMichan/nook/issues/12",
           "repository_url": "https://api.github.com/repos/IAMichan/nook",
           "labels": [{"name": "bug"}, {"name": "p1"}], "assignees": [{"login": "ada"}], "user": {"login": "grace"},
           "created_at": "2026-11-30T09:00:00Z", "updated_at": "2026-12-01T10:15:30Z"},
          {"number": 13, "title": "A pull request", "state": "open", "pull_request": {"url": "x"},
           "html_url": "https://github.com/IAMichan/nook/pull/13", "repository_url": "https://api.github.com/repos/IAMichan/nook"}
        ]}
        """
        let issues = try XCTUnwrap(GitHubIssues.parseSearch(data(fixture), involvement: .assigned))
        XCTAssertEqual(issues.count, 1)
        let issue = try XCTUnwrap(issues.first)
        XCTAssertEqual(issue.source, .github)
        XCTAssertEqual(issue.container, "IAMichan/nook")
        XCTAssertEqual(issue.number, 12)
        XCTAssertEqual(issue.reference, "IAMichan/nook#12")
        XCTAssertEqual(issue.labels, ["bug", "p1"])
        XCTAssertEqual(issue.assignees, ["ada"])
        XCTAssertEqual(issue.author, "grace")
        XCTAssertEqual(issue.state, .open)
        XCTAssertEqual(issue.involvement, [.assigned])
        XCTAssertEqual(issue.updated, ISO8601DateFormatter().date(from: "2026-12-01T10:15:30Z"))
    }

    func testGitHubErrorAnswerIsNotAnEmptyList() {
        XCTAssertNil(GitHubIssues.parseSearch(data(#"{"message": "Bad credentials"}"#), involvement: .assigned))
        XCTAssertEqual(GitHubIssues.parseSearch(data(#"{"total_count": 0, "items": []}"#), involvement: .assigned), [])
    }

    // MARK: GitLab

    func testGitLabPaths() {
        XCTAssertTrue(GitLabIssues.path(.assigned).hasPrefix("/issues?scope=assigned_to_me&state=all"))
        XCTAssertTrue(GitLabIssues.path(.created).hasPrefix("/issues?scope=created_by_me&state=all"))
        XCTAssertTrue(GitLabIssues.path(.mentioned).hasPrefix("/todos?type=Issue&action=mentioned"))
    }

    func testGitLabIssuesAndMentionTodos() throws {
        let issuesFixture = """
        [{"iid": 7, "title": "Slow pipeline", "description": "It takes ages", "state": "opened",
          "web_url": "https://gitlab.com/group/sub/app/-/issues/7", "references": {"full": "group/sub/app#7"},
          "labels": ["ci"], "assignees": [{"username": "ada"}], "author": {"username": "linus"},
          "created_at": "2026-11-01T08:00:00.000Z", "updated_at": "2026-12-02T08:00:00.123Z"},
         {"iid": 8, "title": "Done", "state": "closed", "web_url": "https://gitlab.com/group/app/-/issues/8"}]
        """
        let issues = try XCTUnwrap(GitLabIssues.parse(data(issuesFixture), involvement: .assigned, host: "gitlab.com"))
        XCTAssertEqual(issues.map(\.number), [7, 8])
        XCTAssertEqual(issues[0].container, "group/sub/app")
        XCTAssertEqual(issues[0].body, "It takes ages")
        XCTAssertEqual(issues[0].labels, ["ci"])
        XCTAssertNotNil(issues[0].updated)
        XCTAssertEqual(issues[1].state, .closed)
        // Without references, the project comes from the web address.
        XCTAssertEqual(issues[1].container, "group/app")

        let todos = """
        [{"id": 1, "action_name": "mentioned", "target_type": "Issue",
          "target": {"iid": 3, "title": "Ping", "state": "opened", "web_url": "https://gitlab.com/g/p/-/issues/3",
                     "references": {"full": "g/p#3"}}}]
        """
        let mentioned = try XCTUnwrap(GitLabIssues.parse(data(todos), involvement: .mentioned, host: "gitlab.com"))
        XCTAssertEqual(mentioned.map(\.reference), ["g/p#3"])
        XCTAssertEqual(mentioned.first?.involvement, [.mentioned])
        XCTAssertNil(GitLabIssues.parse(data(#"{"message": "401 Unauthorized"}"#), involvement: .assigned, host: "gitlab.com"))
    }

    // MARK: Gitea and Forgejo

    func testGiteaSearchSkipsPullRequests() throws {
        XCTAssertEqual(GiteaIssues.path(.mentioned), "/repos/issues/search?type=issues&state=all&limit=50&mentioned=true")
        let fixture = """
        [{"number": 4, "title": "Docs typo", "body": "", "state": "open", "html_url": "https://codeberg.org/me/site/issues/4",
          "repository": {"full_name": "me/site"}, "labels": [{"name": "docs"}], "assignee": {"login": "me"},
          "user": {"login": "you"}, "pull_request": null, "updated_at": "2026-12-03T12:00:00+01:00"},
         {"number": 5, "title": "PR", "state": "open", "html_url": "https://codeberg.org/me/site/pulls/5",
          "repository": {"full_name": "me/site"}, "pull_request": {"merged": false}}]
        """
        let issues = try XCTUnwrap(GiteaIssues.parse(data(fixture), involvement: .created, host: "codeberg.org"))
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].reference, "me/site#4")
        XCTAssertEqual(issues[0].assignees, ["me"])
        XCTAssertEqual(issues[0].host, "codeberg.org")
        XCTAssertNotNil(issues[0].updated)
    }

    // MARK: Linear

    func testLinearAssignedAndCreatedMerge() throws {
        let node = """
        {"identifier": "ENG-42", "title": "Fix login", "description": "Users get logged out", "url": "https://linear.app/acme/issue/ENG-42/fix-login",
         "createdAt": "2026-11-20T10:00:00.000Z", "updatedAt": "2026-12-01T10:00:00.000Z", "state": {"name": "In Progress", "type": "started"},
         "team": {"key": "ENG"}, "labels": {"nodes": [{"name": "Bug"}]}, "assignee": {"displayName": "ada", "name": "Ada L"},
         "creator": {"displayName": "", "name": "Grace H"}}
        """
        let done = """
        {"identifier": "ENG-7", "title": "Old", "url": "https://linear.app/acme/issue/ENG-7/old", "state": {"name": "Done", "type": "completed"},
         "team": {"key": "ENG"}, "labels": {"nodes": []}}
        """
        let fixture = """
        {"data": {"viewer": {"assignedIssues": {"nodes": [\(node), \(done)]}, "createdIssues": {"nodes": [\(node)]}}}}
        """
        let issues = try XCTUnwrap(LinearIssues.parse(data(fixture)))
        XCTAssertEqual(issues.map(\.key), ["ENG-42", "ENG-7"])
        XCTAssertEqual(issues[0].involvement, [.assigned, .created])
        XCTAssertEqual(issues[0].status, "In Progress")
        XCTAssertEqual(issues[0].state, .open)
        XCTAssertEqual(issues[0].container, "ENG")
        XCTAssertEqual(issues[0].reference, "ENG-42")
        XCTAssertEqual(issues[0].author, "Grace H")
        XCTAssertEqual(issues[1].state, .closed)
        XCTAssertTrue(LinearIssues.query.contains("assignedIssues"))
        XCTAssertNil(LinearIssues.parse(data(#"{"errors": [{"message": "Authentication required"}], "data": null}"#)))
    }

    // MARK: Jira

    func testJiraSearchAndDocumentText() throws {
        XCTAssertEqual(JiraIssues.jql(.assigned), "assignee = currentUser() ORDER BY updated DESC")
        XCTAssertNil(JiraIssues.jql(.mentioned))
        XCTAssertEqual(JiraIssues.normalizeSite("https://Acme.atlassian.net/jira/your-work"), "acme.atlassian.net")
        XCTAssertNil(JiraIssues.normalizeSite("not a site"))
        let fixture = """
        {"issues": [{"key": "PROJ-7", "fields": {
          "summary": "Export breaks", "status": {"name": "In Review", "statusCategory": {"key": "indeterminate"}},
          "labels": ["export"], "assignee": {"displayName": "Ada"}, "reporter": {"displayName": "Grace"},
          "project": {"key": "PROJ"}, "created": "2026-11-28T09:30:00.000+0100", "updated": "2026-12-01T10:15:30.000+0100",
          "description": {"type": "doc", "version": 1, "content": [
            {"type": "paragraph", "content": [{"type": "text", "text": "It breaks on "}, {"type": "text", "text": "CSV"}]},
            {"type": "bulletList", "content": [{"type": "listItem", "content": [{"type": "paragraph", "content": [{"type": "text", "text": "Step one"}]}]}]}
          ]}}},
          {"key": "PROJ-1", "fields": {"summary": "Done one", "status": {"name": "Done", "statusCategory": {"key": "done"}}}}
        ], "isLast": true}
        """
        let issues = try XCTUnwrap(JiraIssues.parse(data(fixture), involvement: .assigned, site: "acme.atlassian.net"))
        XCTAssertEqual(issues.map(\.key), ["PROJ-7", "PROJ-1"])
        XCTAssertEqual(issues[0].url, "https://acme.atlassian.net/browse/PROJ-7")
        XCTAssertEqual(issues[0].body, "It breaks on CSV\n- Step one")
        XCTAssertEqual(issues[0].status, "In Review")
        XCTAssertEqual(issues[0].state, .open)
        XCTAssertNotNil(issues[0].updated)
        XCTAssertEqual(issues[1].state, .closed)
        XCTAssertEqual(issues[1].container, "PROJ")
        XCTAssertNil(JiraIssues.parse(data(#"{"errorMessages": ["Unauthorized"]}"#), involvement: .assigned, site: "acme.atlassian.net"))
    }
}
