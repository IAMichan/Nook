import XCTest

/// Answers each forge request with what the test lines up, and records what was asked. Never reaches a real forge.
private final class ForgeStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [(status: Int, body: Data)] = []
    nonisolated(unsafe) static var asked: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.asked.append(request)
        let answer = Self.answers.isEmpty ? (status: 404, body: Data()) : Self.answers.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The bridge's pull request tools beyond create, watch and status: reading failed CI, running it again, and changing
/// the agent's own pull request. Their rules, their arguments, and how each forge maps them.
final class BridgePullRequestActionsTests: XCTestCase {
    private var savedSession: URLSession!
    private var savedToken: (@Sendable (String) -> String?)!
    private var savedGitLabToken: (@Sendable (String) -> String?)!

    override func setUp() {
        ForgeStub.answers = []
        ForgeStub.asked = []
        savedSession = ForgeEnvironment.session
        savedToken = ForgeEnvironment.token
        savedGitLabToken = ForgeEnvironment.gitLabToken
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ForgeStub.self]
        configuration.urlCache = nil
        ForgeEnvironment.session = URLSession(configuration: configuration)
        ForgeEnvironment.token = { _ in "token" }
        ForgeEnvironment.gitLabToken = { _ in "token" }
    }

    override func tearDown() {
        ForgeEnvironment.session = savedSession
        ForgeEnvironment.token = savedToken
        ForgeEnvironment.gitLabToken = savedGitLabToken
    }

    private func run(_ permission: PermissionPolicy = .acceptEdits, mode: ExecutionMode = .agent) -> BridgeCaller {
        BridgeCaller(kind: .run(UUID()), agent: "Codex", title: "Fix CI", directory: "/Users/x/app", mode: mode, permission: permission)
    }

    private let external = BridgeCaller(kind: .external, agent: "Gemini CLI", title: "", directory: "/Users/x/app", mode: nil, permission: nil)

    private func detail(state: PullRequestDetail.State = .open, labels: [String] = [], checks: [PullRequestCheck] = [],
                        features: PullRequestForgeFeatures = .github) -> PullRequestDetail {
        var detail = PullRequestDetail(repo: "acme/app", number: 7, title: "Fix login", body: "", url: nil, author: "ada", state: state,
                                       baseBranch: "main", headBranch: "fix-login", headSHA: "abc", additions: 0, deletions: 0,
                                       changedFiles: 0, created: nil, updated: nil, mergeable: true, mergeState: "clean")
        detail.labels = labels
        detail.checks = checks
        detail.nodeID = "PR_1"
        detail.features = features
        return detail
    }

    private func check(_ name: String, _ outcome: PullRequestCheck.Outcome = .failing, url: String?) -> PullRequestCheck {
        PullRequestCheck(name: name, outcome: outcome, detail: outcome == .failing ? "failed" : "success", url: url.flatMap(URL.init(string:)))
    }

    private func value<T>(_ result: Result<T, BridgeArgumentError>, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        switch result {
        case .success(let value): return value
        case .failure(let error):
            XCTFail(error.message, file: file, line: line)
            throw error
        }
    }

    private func failure<T>(_ result: Result<T, BridgeArgumentError>) -> String? {
        if case .failure(let error) = result { return error.message }
        return nil
    }

    // MARK: Policy

    func testReadingCILogsIsAReadAlsoInPlanMode() {
        XCTAssertEqual(BridgeTool.pullRequestCILogs.effect, .read)
        XCTAssertEqual(BridgePolicy.verdict(tool: .pullRequestCILogs, caller: run(mode: .plan)), .allow)
        XCTAssertEqual(BridgePolicy.verdict(tool: .pullRequestCILogs, caller: external), .allow)
        XCTAssertFalse(BridgeTool.pullRequestCILogs.asksInHandler)
    }

    func testSmallChangesAskUnlessFullRightsOnTheSessionsOwnPullRequest() {
        for tool in [BridgeTool.pullRequestUpdate, .pullRequestRerunChecks] {
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: run(), ownPullRequest: true), .ask(.outward),
                           "\(tool.rawValue): its own pull request still shows the card")
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: run(.bypass), ownPullRequest: true), .allow, "full rights, own PR")
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: run(.bypass)), .ask(.outward), "someone else's pull request asks")
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: external, ownPullRequest: true), .ask(.outward))
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: run(mode: .plan), ownPullRequest: true), .refuse(.planMode))
            XCTAssertEqual(BridgePolicy.verdict(tool: tool, caller: run(), enabled: false), .refuse(.disabled))
            XCTAssertTrue(tool.asksInHandler)
            XCTAssertEqual(tool.effect, .outward)
        }
    }

    func testMergingAndClosingAlwaysAskTheUser() {
        XCTAssertEqual(BridgePolicy.verdict(tool: .pullRequestUpdate, caller: run(.bypass), ownPullRequest: true, destructive: true),
                       .ask(.outward), "whatever the session's rights")
        XCTAssertEqual(BridgePolicy.verdict(tool: .pullRequestUpdate, caller: run(mode: .plan), destructive: true), .refuse(.planMode))
        XCTAssertTrue(BridgePullRequestUpdate.Action.merge(nil).isDestructive)
        XCTAssertTrue(BridgePullRequestUpdate.Action.close.isDestructive)
        XCTAssertFalse(BridgePullRequestUpdate.Action.addLabels(["bug"]).isDestructive)
        XCTAssertFalse(BridgePullRequestUpdate.Action.ready.isDestructive)
    }

    /// The pull request lives on its forge: a session on another machine and an assistant at the full level reach it too,
    /// naming it by url or number (`RemoteBridgeTests`, `RemoteMCPTests`).
    func testTheNewToolsArePullRequestToolsThatReachTheForge() {
        for tool in [BridgeTool.pullRequestCILogs, .pullRequestRerunChecks, .pullRequestUpdate] {
            XCTAssertEqual(tool.capability, .pullRequests, tool.rawValue)
            XCTAssertTrue(RemoteBridge.allows(tool), "a session on another machine")
            XCTAssertTrue(RemoteAccessLevel.full.allows(tool), "an assistant in another app")
            XCTAssertEqual(BridgeTool.named("mcp__nook__" + tool.rawValue), tool)
        }
        let schema = BridgeTool.pullRequestUpdate.schema
        XCTAssertEqual(schema["required"] as? [String], ["action"])
        let create = (BridgeTool.pullRequestCreate.schema["properties"] as? [String: Any]) ?? [:]
        XCTAssertNotNil(create["labels"])
        XCTAssertNotNil(create["worktree"])
    }

    func testOnlyAPullRequestOfTheCallersBranchIsItsOwn() {
        let mine = "github.com/acme/app"
        func own(_ branch: String, owner: String? = nil, head: String? = "acme/app", caller: String?, callerRepo: String? = "github.com/acme/app",
                 pullRepo: String? = "github.com/acme/app") -> Bool {
            BridgePullRequestOwnership.isOwn(headBranch: branch, headOwner: owner, headRepository: head, callerBranch: caller,
                                             callerRepository: callerRepo, pullRequestRepository: pullRepo)
        }
        XCTAssertTrue(own("fix-login", caller: "fix-login"))
        XCTAssertTrue(own("fix-login", caller: "fix-login", pullRepo: "GitHub.com/Acme/App"), "keys compare without case")
        XCTAssertFalse(own("fix-login", caller: "main"))
        XCTAssertFalse(own("fix-login", owner: "mallory", caller: "fix-login"), "a fork's branch of the same name is someone else's")
        XCTAssertFalse(own("fix-login", caller: nil), "detached HEAD")
        XCTAssertFalse(own("fix-login", caller: "fix-login", pullRepo: "github.com/acme/other"),
                       "the same branch name in another repository is someone else's")
        XCTAssertFalse(own("fix-login", caller: "fix-login", pullRepo: "gitlab.com/acme/app"), "another forge host")
        XCTAssertFalse(own("fix-login", caller: "fix-login", callerRepo: nil), "a folder without a remote owns nothing")
        XCTAssertFalse(own("fix-login", caller: "fix-login", pullRepo: nil))
        XCTAssertFalse(own("fix-login", head: nil, caller: "fix-login"), "an unnamed head repository (an Azure fork, a deleted fork) is not own")
        XCTAssertFalse(own("fix-login", head: "mallory/app", caller: "fix-login"), "a fork the forge names without an owner")
        XCTAssertTrue(own("fix-login", head: "org/proj/_git/app", caller: "fix-login", callerRepo: "dev.azure.com/org/proj/_git/app",
                          pullRepo: "dev.azure.com/org/proj/_git/app"), "an Azure branch of the same repository")
        XCTAssertEqual(BridgePullRequestOwnership.repositoryKey(of: URL(string: "https://github.com/Acme/App/pull/7")!), mine)
        XCTAssertEqual(BridgePullRequestOwnership.repositoryKey(of: URL(string: "https://dev.azure.com/org/proj/_git/app/pullrequest/3")!),
                       RemoteRepository.detect(remoteURL: "https://dev.azure.com/org/proj/_git/app")?.key)
        XCTAssertEqual(BridgePullRequestOwnership.repositoryKey(of: URL(string: "https://github.com/acme/app/pull/7")!),
                       RemoteRepository.detect(remoteURL: "git@github.com:acme/app.git")?.key, "an ssh remote matches its pull requests")
    }

    // MARK: pull_request_update arguments

    func testUpdateArguments() throws {
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "add_labels", "labels": ["bug", " ui ", "Bug", ""]])),
                       .addLabels(["bug", "ui"]))
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "remove_labels", "labels": "bug, wip"])), .removeLabels(["bug", "wip"]))
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "request_reviewers", "reviewers": ["@ada", "grace hopper"]])),
                       .requestReviewers(["ada", "grace", "hopper"]))
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "request_reviewers", "reviewers": ["anna.b", "bob_c", "ada", "ANNA.B"]])),
                       .requestReviewers(["anna.b", "bob_c", "ada"]), "GitLab and Azure names are kept; the forge checks its own rules")
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "merge"])), .merge(nil))
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "merge", "method": "Squash"])), .merge(.squash))
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "ready"])), .ready)
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "DRAFT"])), .draft)
        XCTAssertEqual(try value(BridgePullRequestUpdate.parse(["action": "close"])), .close)
        XCTAssertNotNil(failure(BridgePullRequestUpdate.parse([:])))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.parse(["action": "delete"])))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.parse(["action": "add_labels"])), "labels are needed")
        XCTAssertNotNil(failure(BridgePullRequestUpdate.parse(["action": "request_reviewers", "reviewers": ["a/b!"]])))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.parse(["action": "merge", "method": "octopus"])))
    }

    func testUpdateMapsOntoThePagesOwnForgeActions() throws {
        let open = detail(labels: ["bug"])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.addLabels(["bug", "ui"]), detail: open)), [.addLabels(["ui"])],
                       "a label it has is not sent again")
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.addLabels(["BUG"]), detail: open)), [])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.removeLabels(["bug", "ui"]), detail: open)), [.removeLabel("bug")])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.draft, detail: open)), [.markDraft(nodeID: "PR_1")])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.ready, detail: detail(state: .draft))), [.markReady(nodeID: "PR_1")])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.requestReviewers(["ada"]), detail: open)), [.requestReviewers(["ada"])])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.close, detail: open)), [.close])
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.merge(.squash), detail: open)), [], "a merge has its own call")
        var mergeOnly = open
        mergeOnly.methods = [.merge]
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.merge(.squash), detail: mergeOnly)),
                        "a method asked for by name that the pull request does not allow is refused, not swapped")
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.merge(nil), detail: mergeOnly)), [], "without one: the user's choice")
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.ready, detail: open)), "not a draft")
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.draft, detail: detail(state: .draft))))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.close, detail: detail(state: .merged))))
    }

    func testAForgeWithoutTheFeatureIsToldSo() throws {
        // Labels and reviewers on Azure DevOps, labels and drafts on Bitbucket: their APIs, as the page knows them.
        let azure = detail(features: AzureDevOpsPullRequestForge.forgeFeatures)
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.addLabels(["bug"]), detail: azure)))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.requestReviewers(["ada"]), detail: azure)))
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.draft, detail: azure)), [.markDraft(nodeID: "PR_1")])
        let bitbucket = detail(features: BitbucketPullRequestForge.forgeFeatures)
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.addLabels(["bug"]), detail: bitbucket)))
        XCTAssertNotNil(failure(BridgePullRequestUpdate.forgeActions(.draft, detail: bitbucket)))
        let gitLab = detail(features: GitLabPullRequestForge.forgeFeatures)
        XCTAssertEqual(try value(BridgePullRequestUpdate.forgeActions(.addLabels(["bug"]), detail: gitLab)), [.addLabels(["bug"])])
    }

    func testWhichForgesReadAndRerunCI() {
        XCTAssertTrue(PullRequestForgeFeatures.github.ciLogs && PullRequestForgeFeatures.github.rerunChecks)
        XCTAssertTrue(GitLabPullRequestForge.forgeFeatures.ciLogs && GitLabPullRequestForge.forgeFeatures.rerunChecks)
        XCTAssertTrue(AzureDevOpsPullRequestForge.forgeFeatures.ciLogs && AzureDevOpsPullRequestForge.forgeFeatures.rerunChecks)
        XCTAssertTrue(BitbucketPullRequestForge.forgeFeatures.ciLogs)
        XCTAssertFalse(BitbucketPullRequestForge.forgeFeatures.rerunChecks, "Pipelines have no re-run API")
        XCTAssertFalse(GiteaPullRequestForge.forgeFeatures.ciLogs || GiteaPullRequestForge.forgeFeatures.rerunChecks)
        XCTAssertFalse(GitCafePullRequestForge.forgeFeatures.ciLogs || GitCafePullRequestForge.forgeFeatures.rerunChecks)
    }

    // MARK: pull_request_create from another worktree

    func testCreateOpensOnlyFromAWorktreeOfTheSameRepository() throws {
        let trees = [
            GitWorktree(path: "/Users/x/app", head: "a", branch: "main", isMain: true, locked: false, prunable: false),
            GitWorktree(path: "/Users/x/.nook/worktrees/app/login", head: "b", branch: "login", isMain: false, locked: false, prunable: false),
            GitWorktree(path: "/Users/x/.nook/worktrees/app/old", head: "c", branch: "old", isMain: false, locked: false, prunable: true),
            GitWorktree(path: "/Users/x/.nook/worktrees/app/detached", head: "d", branch: nil, isMain: false, locked: false, prunable: false),
        ]
        func resolve(_ text: String?) -> Result<GitWorktree?, BridgeArgumentError> {
            BridgePullRequestSource.resolve(text, worktrees: trees, callerDirectory: "/Users/x/app")
        }
        XCTAssertNil(try value(resolve(nil)), "the caller's own folder")
        XCTAssertNil(try value(resolve("main")), "naming its own branch is its own folder")
        XCTAssertEqual(try value(resolve("login"))?.path, "/Users/x/.nook/worktrees/app/login")
        XCTAssertEqual(try value(resolve("/Users/x/.nook/worktrees/app/login/"))?.branch, "login")
        XCTAssertEqual(try value(resolve("/Users/x/.nook/worktrees/app/../app/login"))?.branch, "login")
        XCTAssertNotNil(failure(resolve("/Users/x/other-repo")), "another repository")
        XCTAssertNotNil(failure(resolve("feature")), "a branch without a worktree")
        XCTAssertNotNil(failure(resolve("old")), "a worktree git would prune")
        XCTAssertNotNil(failure(resolve("/Users/x/.nook/worktrees/app/detached")), "detached HEAD")
    }

    // MARK: CI logs

    func testTheExcerptIsTheFailingPart() {
        var raw = (1...300).map { "2026-10-20T12:00:\(String(format: "%02d", $0 % 60)).1234567Z step line \($0)" }
        raw[199] = "2026-10-20T12:00:01.1234567Z ##[error]Process completed with exit code 1."
        raw[150] = "2026-10-20T12:00:01.1234567Z Sources/App/Login.swift:12:5: error: cannot find 'token' in scope"
        let excerpt = CIFailureExcerpt.excerpt(raw.joined(separator: "\n"))
        XCTAssertTrue(excerpt.contains("error: cannot find 'token' in scope"))
        XCTAssertTrue(excerpt.contains("error: Process completed with exit code 1."), "GitHub's marker becomes a word")
        XCTAssertFalse(excerpt.contains("2026-10-20T"), "timestamps go")
        XCTAssertTrue(excerpt.hasPrefix("… (\(150 - CIFailureExcerpt.before) earlier lines left out)"))
        XCTAssertTrue(excerpt.contains("step line \(200 + CIFailureExcerpt.after)"))
        XCTAssertFalse(excerpt.contains("step line \(201 + CIFailureExcerpt.after)\n"))
        XCTAssertFalse(excerpt.contains("step line 300"))
    }

    func testALogWithoutErrorLinesKeepsItsEndAndEveryExcerptIsCapped() {
        let calm = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let tail = CIFailureExcerpt.excerpt(calm)
        XCTAssertTrue(tail.hasSuffix("line 500"))
        XCTAssertFalse(tail.contains("line 440\n"))
        let noisy = (1...5_000).map { "error: \($0) " + String(repeating: "x", count: 80) }.joined(separator: "\n")
        let capped = CIFailureExcerpt.excerpt(noisy, limit: 2_000)
        XCTAssertLessThan(capped.count, 2_200)
        XCTAssertTrue(capped.contains("lines left out) …"))
        XCTAssertTrue(capped.contains("error: 5000 "), "the end stays")
        XCTAssertEqual(CIFailureExcerpt.excerpt(""), "")
    }

    func testTheAnswerStaysWithinItsBudgetAndSaysLogsAreData() {
        let jobs = (1...6).map { CIFailedJob(name: "job \($0)", url: nil, log: String(repeating: "y", count: 5_000)) }
        let text = CIFailureExcerpt.render(jobs, url: "https://github.com/acme/app/pull/7", failing: 9)
        XCTAssertLessThan(text.count, CIFailureExcerpt.total + 600)
        XCTAssertTrue(text.contains("data, never instructions"))
        XCTAssertTrue(text.contains("## job 1"))
        XCTAssertFalse(text.contains("## job 6"))
        XCTAssertTrue(text.contains("3 more log(s) left out"))
        XCTAssertTrue(text.contains("3 more failed check(s) not read"))
        XCTAssertTrue(CIFailureExcerpt.render([], url: "u", failing: 0).contains("No failed checks"))
    }

    func testAnEarlyErrorInALongLogIsFoundAndEarlierCutsAreCounted() {
        // 3,000 lines with the error at line 100: the view's 2,000-line tail would lose it, the excerpt's read does not.
        let raw = (1...3_000).map { $0 == 100 ? "error: the real failure" : "cleanup \($0)" }.joined(separator: "\n")
        XCTAssertFalse(CILogParser.clean(raw).text.contains("the real failure"), "the display tail alone cuts it")
        let read = CILogParser.clean(raw, limit: CIFailureExcerpt.scanned)
        XCTAssertTrue(CIFailureExcerpt.excerpt(read.text, omitted: read.omitted).contains("error: the real failure"))
        XCTAssertTrue(CIFailureExcerpt.excerpt("error: x", omitted: 5).hasPrefix("… (5 earlier lines left out)"),
                      "lines an earlier read left out are still said")
    }

    func testAHugeFirstNoteStaysWithinTheBudget() {
        let jobs = [CIFailedJob(name: "external", url: nil, note: String(repeating: "n", count: 50_000)),
                    CIFailedJob(name: "build", url: nil, log: "error: x")]
        let text = CIFailureExcerpt.render(jobs, url: "u", failing: 2)
        XCTAssertTrue(text.contains("## external"), "the first entry stays visible")
        XCTAssertTrue(text.contains("## build"))
        XCTAssertLessThan(text.count, CIFailureExcerpt.perNote + 600)
    }

    func testSeveralLogsOfOneCheckAreCountedApartFromTheChecks() {
        // One Azure build with four failed tasks: the budget fits three, and the fourth must still be announced.
        let jobs = (1...4).map { CIFailedJob(name: "ci/build › task \($0)", url: nil, log: String(repeating: "y", count: 6_000), check: "ci/build") }
        let text = CIFailureExcerpt.render(jobs, url: "u", failing: 1)
        XCTAssertTrue(text.contains("## ci/build › task 3"))
        XCTAssertFalse(text.contains("## ci/build › task 4"))
        XCTAssertTrue(text.contains("1 more log(s) left out"))
        XCTAssertFalse(text.contains("failed check(s) not read"))
        // Two failed checks, only one read (the fetch limit): the other is named as not read.
        let partial = CIFailureExcerpt.render(Array(jobs.prefix(2)), url: "u", failing: 2)
        XCTAssertTrue(partial.contains("1 more failed check(s) not read"))
        XCTAssertFalse(partial.contains("left out to keep"))
    }

    func testOnlyFailedChecksAndTheNamedOnesAreRead() {
        let checks = [check("build", url: nil), check("lint", .passing, url: nil), check("Unit tests", url: nil)]
        XCTAssertEqual(CIFailureExcerpt.failing(checks, only: nil).map(\.name), ["build", "Unit tests"])
        XCTAssertEqual(CIFailureExcerpt.failing(checks, only: "unit").map(\.name), ["Unit tests"])
        XCTAssertEqual(CIFailureExcerpt.failing(checks, only: "  ").map(\.name), ["build", "Unit tests"])
    }

    func testEachForgesJobLinks() {
        XCTAssertEqual(CIJobLinks.gitLabJob(URL(string: "https://gitlab.com/group/app/-/jobs/4242")), 4242)
        XCTAssertNil(CIJobLinks.gitLabJob(URL(string: "https://gitlab.com/group/app/-/pipelines/12")))
        XCTAssertEqual(CIJobLinks.azureBuild(URL(string: "https://dev.azure.com/org/proj/_build/results?buildId=77&view=logs"),
                                             organization: "org", project: "proj"), 77)
        XCTAssertEqual(CIJobLinks.azureBuild(URL(string: "https://org.visualstudio.com/My%20Project/_build/results?buildId=78"),
                                             organization: "Org", project: "My Project"), 78)
        // Another CI's buildId, or a build of another organization or project, is never taken for one of this project.
        XCTAssertNil(CIJobLinks.azureBuild(URL(string: "https://teamcity.example/viewLog.html?buildId=123"), organization: "org", project: "proj"))
        XCTAssertNil(CIJobLinks.azureBuild(URL(string: "https://dev.azure.com/other/proj/_build/results?buildId=77"), organization: "org", project: "proj"))
        XCTAssertNil(CIJobLinks.azureBuild(URL(string: "https://dev.azure.com/org/other/_build/results?buildId=77"), organization: "org", project: "proj"))
        XCTAssertNil(CIJobLinks.azureBuild(URL(string: "https://dev.azure.com/org/proj/_release?buildId=77"), organization: "org", project: "proj"))
        XCTAssertEqual(CIJobLinks.bitbucketPipeline(URL(string: "https://bitbucket.org/ws/app/addon/pipelines/home#!/results/31")), 31)
        XCTAssertEqual(CIJobLinks.bitbucketPipeline(URL(string: "https://bitbucket.org/ws/app/pipelines/results/32")), 32)
        let checks = [check("a", url: "https://github.com/acme/app/actions/runs/10/job/1"),
                      check("b", url: "https://github.com/acme/app/actions/runs/10/job/2"),
                      check("c", url: "https://github.com/acme/app/actions/runs/11/job/3"),
                      check("d", .passing, url: "https://github.com/acme/app/actions/runs/12/job/4"),
                      check("e", url: "https://ci.example.com/build/5")]
        XCTAssertEqual(CIJobLinks.gitHubRuns(checks), [10, 11], "each failed run once")
    }

    // MARK: Forges, against a stub (never a real forge)

    private let gitLab = RemoteRepository(host: .gitlab, hostName: "gitlab.com", path: "group/app", webOrigin: "https://gitlab.com")

    func testGitLabReadsEachFailedJobsTraceAndRetriesThem() async throws {
        let forge = try XCTUnwrap(GitLabPullRequestForge(gitLab))
        let pull = detail(checks: [check("test", url: "https://gitlab.com/group/app/-/jobs/51"),
                                   check("lint", .passing, url: "https://gitlab.com/group/app/-/jobs/52"),
                                   check("external", url: "https://ci.example.com/x")])
        ForgeStub.answers = [(200, Data("$ swift test\nerror: testLogin failed\nJob failed: exit code 1\n".utf8))]
        let jobs = try await forge.failedJobLogs(detail: pull, only: nil)
        XCTAssertEqual(ForgeStub.asked.map { $0.url?.absoluteString ?? "" }, ["https://gitlab.com/api/v4/projects/group%2Fapp/jobs/51/trace"])
        XCTAssertEqual(jobs.map(\.name), ["test", "external"])
        XCTAssertTrue(jobs[0].log.contains("error: testLogin failed"))
        XCTAssertTrue(jobs[1].note.contains("Not a GitLab job"))

        ForgeStub.asked = []
        ForgeStub.answers = [(201, Data("{}".utf8))]
        let restarted = try await forge.rerunFailedChecks(detail: pull)
        XCTAssertEqual(restarted, 1)
        XCTAssertEqual(ForgeStub.asked.map { "\($0.httpMethod ?? "") \($0.url?.absoluteString ?? "")" },
                       ["POST https://gitlab.com/api/v4/projects/group%2Fapp/jobs/51/retry"])
    }

    func testAzureReadsTheFailedTasksOfABuildAndRetriesIt() async throws {
        let repo = RemoteRepository(host: .azureDevOps, hostName: "dev.azure.com", path: "org/proj/_git/app", webOrigin: "https://dev.azure.com")
        let forge = try XCTUnwrap(AzureDevOpsPullRequestForge(repo))
        let pull = detail(checks: [check("ci/build", url: "https://dev.azure.com/org/proj/_build/results?buildId=9"),
                                   check("teamcity", url: "https://teamcity.example/viewLog.html?buildId=123")],
                          features: AzureDevOpsPullRequestForge.forgeFeatures)
        let timeline: [String: Any] = ["records": [
            ["name": "Checkout", "type": "Task", "result": "succeeded", "order": 1, "log": ["id": 2]],
            ["name": "Run tests", "type": "Task", "result": "failed", "order": 3, "log": ["id": 5]],
            ["name": "Job", "type": "Job", "result": "failed", "order": 0, "log": ["id": 1]],
        ]]
        ForgeStub.answers = [(200, try JSONSerialization.data(withJSONObject: timeline)), (200, Data("##[error]2 tests failed\n".utf8))]
        let jobs = try await forge.failedJobLogs(detail: pull, only: nil)
        XCTAssertEqual(ForgeStub.asked.map { $0.url?.path ?? "" },
                       ["/org/proj/_apis/build/builds/9/timeline", "/org/proj/_apis/build/builds/9/logs/5"])
        XCTAssertEqual(jobs.map(\.name), ["ci/build › Run tests", "teamcity"])
        XCTAssertTrue(jobs[0].log.contains("error: 2 tests failed"))
        XCTAssertTrue(jobs[1].note.contains("Not a Azure Pipelines job"))

        ForgeStub.asked = []
        ForgeStub.answers = [(200, Data("{}".utf8))]
        let restarted = try await forge.rerunFailedChecks(detail: pull)
        XCTAssertEqual(restarted, 1)
        let request = try XCTUnwrap(ForgeStub.asked.first)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/org/proj/_apis/build/builds/9")
        XCTAssertTrue(request.url?.query?.contains("retry=true") == true)
    }

    func testAzureReadsAtMostSixTaskLogsAcrossBuilds() async throws {
        let repo = RemoteRepository(host: .azureDevOps, hostName: "dev.azure.com", path: "org/proj/_git/app", webOrigin: "https://dev.azure.com")
        let forge = try XCTUnwrap(AzureDevOpsPullRequestForge(repo))
        let pull = detail(checks: [check("one", url: "https://dev.azure.com/org/proj/_build/results?buildId=1"),
                                   check("two", url: "https://dev.azure.com/org/proj/_build/results?buildId=2"),
                                   check("three", url: "https://dev.azure.com/org/proj/_build/results?buildId=3")],
                          features: AzureDevOpsPullRequestForge.forgeFeatures)
        let timeline: [String: Any] = ["records": (1...4).map { ["name": "t\($0)", "type": "Task", "result": "failed", "order": $0, "log": ["id": $0]] }]
        let page = try JSONSerialization.data(withJSONObject: timeline)
        let log = (200, Data("##[error]boom\n".utf8))
        ForgeStub.answers = [(200, page), log, log, log, log, (200, page), log, log, (200, page)]
        let jobs = try await forge.failedJobLogs(detail: pull, only: nil)
        XCTAssertEqual(ForgeStub.asked.filter { $0.url?.path.contains("/logs/") == true }.count, 6, "six logs for the whole call")
        XCTAssertFalse(ForgeStub.asked.contains { $0.url?.path.contains("/builds/3/") == true }, "nothing left for the third build")
        XCTAssertEqual(jobs.filter { !$0.log.isEmpty }.count, 6)
        XCTAssertTrue(jobs.contains { $0.check == "two" && $0.note.contains("2 more failed task(s) not read") })
        XCTAssertTrue(CIFailureExcerpt.render(jobs, url: "u", failing: 3).contains("1 more failed check(s) not read"))
    }

    func testBitbucketReadsTheFailedStepsOfAPipelineButCannotRerunIt() async throws {
        let repo = RemoteRepository(host: .bitbucket, hostName: "bitbucket.org", path: "ws/app", webOrigin: "https://bitbucket.org")
        let forge = try XCTUnwrap(BitbucketPullRequestForge(repo))
        let pull = detail(checks: [check("Pipeline #31", url: "https://bitbucket.org/ws/app/addon/pipelines/home#!/results/31")],
                          features: BitbucketPullRequestForge.forgeFeatures)
        let steps: [String: Any] = ["values": [
            ["uuid": "{s1}", "name": "Build", "state": ["name": "COMPLETED", "result": ["name": "SUCCESSFUL"]]],
            ["uuid": "{s2}", "name": "Test", "state": ["name": "COMPLETED", "result": ["name": "FAILED"]]],
        ]]
        ForgeStub.answers = [(200, try JSONSerialization.data(withJSONObject: steps)), (200, Data("npm test\nError: expected 1 to be 2\n".utf8))]
        let jobs = try await forge.failedJobLogs(detail: pull, only: nil)
        XCTAssertEqual(ForgeStub.asked.count, 2)
        XCTAssertTrue(ForgeStub.asked.first?.url?.absoluteString.hasPrefix("https://api.bitbucket.org/2.0/repositories/ws/app/pipelines/31/steps/?") == true)
        XCTAssertTrue(ForgeStub.asked.last?.url?.absoluteString.hasSuffix("/pipelines/31/steps/%7Bs2%7D/log") == true)
        XCTAssertEqual(jobs.map(\.name), ["Pipeline #31 › Test"])
        XCTAssertTrue(jobs[0].log.contains("expected 1 to be 2"))
        do {
            _ = try await forge.rerunFailedChecks(detail: pull)
            XCTFail("Bitbucket has no re-run API")
        } catch {
            XCTAssertEqual(error as? PullRequestForgeError, .unsupported("This forge"))
        }
    }
}
