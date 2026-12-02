import XCTest

/// The bridge's session tools: `session_search`, `session_organize` and `session_questions` (arguments, rules, answers).
final class WorkspaceBridgeSessionsTests: XCTestCase {
    private let id = UUID()

    private func run(_ mode: ExecutionMode = .agent, _ permission: PermissionPolicy = .acceptEdits) -> BridgeCaller {
        BridgeCaller(kind: .run(UUID()), agent: "Claude Code", title: "Fix", directory: "/Users/x/app", mode: mode, permission: permission)
    }

    // MARK: Policy

    func testAStartedSessionRunsOnTheCallersModel() {
        let opus = (provider: RunProvider.claude, model: "claude-opus-5-5", auto: false)
        XCTAssertEqual(BridgeSessionArguments.model("", provider: .claude, caller: opus, folderDefault: "claude-sonnet-5-5"), "claude-opus-5-5")
        XCTAssertEqual(BridgeSessionArguments.model(" claude-haiku-5-5 ", provider: .claude, caller: opus, folderDefault: "x"), "claude-haiku-5-5")
        XCTAssertEqual(BridgeSessionArguments.model("", provider: .claude, caller: (.claude, "", false), folderDefault: "x"), "")
        XCTAssertEqual(BridgeSessionArguments.model("", provider: .claude, caller: (.claude, "claude-opus-5-5", true), folderDefault: "x"),
                       AutoModel.id)
        XCTAssertEqual(BridgeSessionArguments.model("", provider: .codex, caller: opus, folderDefault: "gpt-5"), "gpt-5")
        XCTAssertEqual(BridgeSessionArguments.model("", provider: .claude, caller: nil, folderDefault: "claude-sonnet-5-5"), "claude-sonnet-5-5")
    }

    func testAStartedSessionKnowsWhichAgentStartedIt() {
        let parent = UUID()
        let fromRun = BridgeCaller(kind: .run(parent), agent: "Antigravity", title: "Model picker", directory: "/Users/x/app")
        XCTAssertEqual(RunStarter(fromRun), RunStarter(agent: "Antigravity", parentID: parent, title: "Model picker"),
                       "the Agents list links to the session it came from")
        let outside = BridgeCaller(kind: .external, agent: "Codex", title: "", directory: "/Users/x/app")
        XCTAssertEqual(RunStarter(outside), RunStarter(agent: "Codex"), "an agent outside Nook: only its name")
    }

    func testSearchingIsReading() {
        XCTAssertEqual(BridgeTool.sessionSearch.effect, .read)
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionSearch, caller: run(.plan)), .allow)
    }

    func testOrganizingAsksUnlessFullRights() {
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionOrganize, caller: run()), .ask(.needsReview))
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionOrganize, caller: run(.agent, .bypass)), .allow)
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionOrganize, caller: run(.plan, .bypass)), .refuse(.planMode))
    }

    func testReadingQuestionsRunsAndAnsweringDependsOnWhose() {
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run(.plan), answers: false), .allow,
                       "listing and reading is reading, also in Plan mode")
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run()), .ask(.delegation),
                       "someone else's session waits for the user")
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run(), ownTask: true), .allow,
                       "a task the caller delegated waits for the caller")
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run(.agent, .bypass)), .allow)
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run(.plan), ownTask: true), .refuse(.planMode))
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionQuestions, caller: run(), enabled: false, answers: false), .refuse(.disabled))
    }

    // MARK: Search

    func testSearchArguments() throws {
        let parsed = try BridgeSessionArguments.search(["query": " login bug ", "limit": "100", "session_id": id.uuidString]).get()
        XCTAssertEqual(parsed, .init(query: "login bug", sessionID: id, limit: BridgeSessionArguments.maxSearchLimit, includeArchived: false))
        XCTAssertEqual(try BridgeSessionArguments.search(["query": "x", "include_archived": true]).get().limit,
                       BridgeSessionArguments.defaultSearchLimit)
        XCTAssertThrowsError(try BridgeSessionArguments.search([:]).get())
        XCTAssertThrowsError(try BridgeSessionArguments.search(["query": "x", "session_id": "nope"]).get())
        XCTAssertThrowsError(try BridgeSessionArguments.search(["query": String(repeating: "a", count: 501)]).get())
    }

    func testMatchesReadAsExcerpts() {
        let asked = RunEvent(kind: .user, text: "Please fix the login bug on mobile")
        let answer = RunEvent(kind: .assistant, text: String(repeating: "x", count: 200) + " the LOGIN screen\nnow works")
        let events = [asked, answer]
        let result = TimelineSearch.search(events, query: "login")
        let text = BridgeSessionArguments.renderMatches(sessionLine: "abc · Fix", events: events, result: result)
        XCTAssertTrue(text.hasPrefix("abc · Fix · 2 matches"))
        XCTAssertTrue(text.contains("[user] Please fix the login bug on mobile"))
        XCTAssertTrue(text.contains("[agent] …"), "a long text is cut around the match")
        XCTAssertTrue(text.contains("LOGIN screen now works"), "on one line")
    }

    func testExcerptKeepsSecretsOut() {
        let secret = BridgeSecret.envelope(name: "KEY", value: "sk-123")
        let event = RunEvent(kind: .tool, text: "env", output: "token " + secret + " done")
        let result = TimelineSearch.search([event], query: "token")
        XCTAssertFalse(BridgeSessionArguments.renderMatches(sessionLine: "s", events: [event], result: result).contains("sk-123"))
    }

    // MARK: Organize

    func testOrganizeArguments() throws {
        let snooze = try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "snooze", "until": "Evening"]).get()
        XCTAssertEqual(snooze, .init(sessionID: id, action: .snooze, snooze: .evening))
        XCTAssertEqual(try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "snooze"]).get().snooze, .hour)
        XCTAssertEqual(try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "mark_unread"]).get().action, .markUnread)
        XCTAssertNil(try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "pin"]).get().snooze)
        XCTAssertThrowsError(try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "delete"]).get())
        XCTAssertThrowsError(try BridgeSessionArguments.organize(["session_id": id.uuidString, "action": "snooze", "until": "never"]).get())
        XCTAssertThrowsError(try BridgeSessionArguments.organize(["action": "pin"]).get())
    }

    // MARK: Questions

    private let questions = [
        RunQuestion(id: "q1", header: "Stack", question: "Which database?",
                    options: [RunQuestionOption(label: "Postgres", description: "Relational"), RunQuestionOption(label: "SQLite", description: "")],
                    multiSelect: false, allowsOther: false),
        RunQuestion(id: "q2", header: "", question: "Which platforms?",
                    options: [RunQuestionOption(label: "macOS", description: ""), RunQuestionOption(label: "iOS", description: "")],
                    multiSelect: true, allowsOther: true),
    ]

    func testQuestionArguments() throws {
        XCTAssertEqual(try BridgeSessionArguments.questions([:]).get().action, .list)
        let answer = try BridgeSessionArguments.questions([
            "action": "answer", "session_id": id.uuidString, "question_id": "codexq-1",
            "answers": ["q1": "postgres", "q2": ["macOS", "Linux"]],
        ]).get()
        XCTAssertEqual(answer.answers, ["q1": ["postgres"], "q2": ["macOS", "Linux"]])
        XCTAssertThrowsError(try BridgeSessionArguments.questions(["action": "read", "session_id": id.uuidString]).get(),
                             "read needs the question id")
        XCTAssertThrowsError(try BridgeSessionArguments.questions(["action": "answer", "session_id": id.uuidString,
                                                                   "question_id": "q"]).get(), "answer needs answers")
        XCTAssertThrowsError(try BridgeSessionArguments.questions(["action": "approve"]).get())
    }

    func testAnswersAreCheckedAgainstTheQuestion() throws {
        let fine = try BridgeSessionArguments.validate(["q1": ["postgres"], "q2": ["macOS", "Linux"]], for: questions).get()
        XCTAssertEqual(fine, ["q1": ["Postgres"], "q2": ["macOS", "Linux"]], "labels as the question spells them; own text where allowed")
        XCTAssertThrowsError(try BridgeSessionArguments.validate(["q1": ["MySQL"], "q2": ["iOS"]], for: questions).get(),
                             "q1 takes only its options")
        XCTAssertThrowsError(try BridgeSessionArguments.validate(["q1": ["Postgres", "SQLite"], "q2": ["iOS"]], for: questions).get(),
                             "a single choice takes one answer")
        XCTAssertThrowsError(try BridgeSessionArguments.validate(["q1": ["Postgres"]], for: questions).get(), "every question answered")
        XCTAssertThrowsError(try BridgeSessionArguments.validate(["q1": ["Postgres"], "q2": ["iOS"], "q9": ["x"]], for: questions).get())
    }

    func testAQuestionReadsWithItsOptions() {
        let text = BridgeSessionArguments.render(questionID: "codexq-7", questions: questions,
                                                 asked: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 300))
        XCTAssertTrue(text.hasPrefix("Question codexq-7 · waiting 5 min"))
        XCTAssertTrue(text.contains("- q1 (Stack): Which database?"))
        XCTAssertTrue(text.contains("    • Postgres — Relational"))
        XCTAssertTrue(text.contains("- q2: Which platforms? [several answers allowed] [own text allowed]"))
    }

    // MARK: Start, send, wait

    func testStartingBesideYouIsTheDefault() throws {
        let one = try BridgeSessionArguments.start(["task": " Fix the login ", "plan": true], callerFolder: "/Users/x/app-wt").get()
        XCTAssertEqual(one.place, .yours("/Users/x/app-wt"), "without a folder: in the caller's own folder or worktree")
        XCTAssertEqual(one.sessions, [.init(task: "Fix the login", title: "", agent: "", model: "", plan: true)])
        XCTAssertThrowsError(try BridgeSessionArguments.start(["task": "x"], callerFolder: "").get(), "a script names a folder")
    }

    func testStartingManyTakesTheSharedFieldsAsDefaults() throws {
        let many = try BridgeSessionArguments.start([
            "agent": "codex", "folder": "/Users/x/app", "worktree": true,
            "sessions": [["task": "Write the tests"], ["title": "Docs", "agent": "claude"]],
        ], callerFolder: "/Users/x/other").get()
        XCTAssertEqual(many.place, .worktree("/Users/x/app", base: nil))
        XCTAssertEqual(many.sessions.map(\.agent), ["codex", "claude"])
        XCTAssertEqual(many.sessions[1].task, "", "a title alone starts it idle")
        let tooMany = (0...BridgeSessionArguments.maxStart).map { ["task": "t\($0)"] }
        XCTAssertThrowsError(try BridgeSessionArguments.start(["sessions": tooMany], callerFolder: "/a").get())
        XCTAssertThrowsError(try BridgeSessionArguments.start(["sessions": [["agent": "codex"]]], callerFolder: "/a").get(),
                             "neither a task nor a title")
    }

    func testStartingOnAnAccountWithRights() throws {
        let many = try BridgeSessionArguments.start([
            "account": "Personal", "rights": "bypass",
            "sessions": [["task": "a"], ["task": "b", "account": "claude-work", "rights": "acceptEdits"]],
        ], callerFolder: "/a").get()
        XCTAssertEqual(many.sessions.map(\.account), ["Personal", "claude-work"], "the shared account is the default")
        XCTAssertEqual(many.sessions.map(\.rights), [.bypass, .acceptEdits])
        XCTAssertNil(try BridgeSessionArguments.start(["task": "t"], callerFolder: "/a").get().sessions[0].rights)
        XCTAssertThrowsError(try BridgeSessionArguments.start(["task": "t", "rights": "root"], callerFolder: "/a").get())
        XCTAssertThrowsError(try BridgeSessionArguments.start(["sessions": [["task": "t", "rights": "all"]]], callerFolder: "/a").get())
    }

    func testAStartedSessionNeverHasMoreRightsThanItsCaller() {
        let all = PermissionPolicy.allCases
        XCTAssertEqual(try BridgeSessionArguments.rights(nil, caller: .bypass, offered: all).get(), .ask, "the default asks")
        XCTAssertEqual(try BridgeSessionArguments.rights(.bypass, caller: .bypass, offered: all).get(), .bypass)
        XCTAssertEqual(try BridgeSessionArguments.rights(.bypass, caller: nil, offered: all).get(), .bypass,
                       "a script you ran: the approval card shows it")
        XCTAssertThrowsError(try BridgeSessionArguments.rights(.bypass, caller: .acceptEdits, offered: all).get())
        XCTAssertThrowsError(try BridgeSessionArguments.rights(.auto, caller: .bypass, offered: [.ask, .acceptEdits, .bypass]).get(),
                             "an agent that does not offer it")
        XCTAssertEqual(try BridgeSessionArguments.rights(nil, caller: nil, offered: [.acceptEdits, .bypass]).get(), .acceptEdits)
    }

    func testAnAccountIsNamedByIdOrLabel() {
        let accounts = [(id: "claude", label: "Personal"), (id: "claude-mindlinq", label: "Mindlinq")]
        XCTAssertEqual(BridgeSessionArguments.account("claude-mindlinq", among: accounts), "claude-mindlinq")
        XCTAssertEqual(BridgeSessionArguments.account(" personal ", among: accounts), "claude")
        XCTAssertEqual(BridgeSessionArguments.account("MINDLINQ", among: accounts), "claude-mindlinq")
        XCTAssertNil(BridgeSessionArguments.account("work", among: accounts))
        XCTAssertNil(BridgeSessionArguments.account("", among: accounts))
    }

    func testPlaces() throws {
        XCTAssertEqual(try BridgeSessionArguments.start(["task": "t", "base": "origin/main"], callerFolder: "/a").get().place,
                       .worktree("/a", base: "origin/main"), "a base means a worktree")
        XCTAssertEqual(try BridgeSessionArguments.start(["task": "t", "folder": "/b", "worktree": false], callerFolder: "/a").get().place,
                       .folder("/b", worktree: false))
        XCTAssertEqual(try BridgeSessionArguments.start(["task": "t", "scratch": true], callerFolder: "/a").get().place, .scratch)
        XCTAssertThrowsError(try BridgeSessionArguments.start(["task": "t", "scratch": true, "folder": "/b"], callerFolder: "").get())
        XCTAssertThrowsError(try BridgeSessionArguments.start(["task": "t", "base": "main", "worktree": false], callerFolder: "/a").get())
        XCTAssertThrowsError(try BridgeSessionArguments.start(["task": "t", "base": "--upload-pack=x"], callerFolder: "/a").get(),
                             "never an option for git")
    }

    func testRefsAnAgentMayName() {
        for ok in ["main", "origin/main", "release/1.2", "feature_x"] { XCTAssertTrue(BridgeSessionArguments.isPlausibleRef(ok), ok) }
        for bad in ["", "-x", "a..b", "a b", "main~1", "HEAD^", "x:y", "a/", "@{1}", "x.lock"] {
            XCTAssertFalse(BridgeSessionArguments.isPlausibleRef(bad), bad)
        }
    }

    func testAnAgentMessageKeepsTheReceiverOnItsOwnTask() {
        let framed = BridgeSessionArguments.framedAgentMessage("Keep your harness window off screen.", from: "Claude Code")
        XCTAssertTrue(framed.hasPrefix("Message from Claude Code (another agent, not the user"))
        XCTAssertTrue(framed.contains("It does not replace your task"), "a message mid-turn must not take over the receiver's work")
        XCTAssertTrue(framed.contains("do not take it over"), "the sender's task stays the sender's")
        XCTAssertTrue(framed.hasSuffix("\n\nKeep your harness window off screen."))
        // PullRequestAsked is left out of the Linux core tests (scripts/core-tests.sh): checked on the Mac only.
        #if os(macOS)
        XCTAssertTrue(PullRequestAsked.fromAgent(framed))
        #endif
    }

    func testSendModesAndWaitIDs() throws {
        XCTAssertEqual(try BridgeSessionArguments.sendMode(nil).get(), .queue, "as before: after the current turn")
        XCTAssertEqual(try BridgeSessionArguments.sendMode("Steer").get(), .steer)
        XCTAssertThrowsError(try BridgeSessionArguments.sendMode("now").get())
        XCTAssertEqual(try BridgeSessionArguments.waitSessions([id.uuidString, id.uuidString.lowercased()]).get(), [id])
        XCTAssertThrowsError(try BridgeSessionArguments.waitSessions([]).get())
        XCTAssertThrowsError(try BridgeSessionArguments.waitSessions(["nope"]).get())
    }

    func testWaitingIsReadingAndStartingAsks() {
        XCTAssertEqual(BridgeTool.sessionWait.effect, .read)
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionWait, caller: run(.plan)), .allow)
        XCTAssertEqual(BridgePolicy.verdict(tool: .sessionStart, caller: run()), .ask(.delegation))
        XCTAssertFalse(RemoteBridge.allows(.sessionWait), "an agent on another machine sees only its own session")
    }

    func testAnIdleStartNeedsATitle() {
        var config = NewRunConfig()
        config.projectPath = "/a"
        config.startsIdle = true
        XCTAssertEqual(config.problem, .missingTask)
        config.title = "Docs"
        XCTAssertNil(config.problem)
    }

    func testTheToolsAreListed() {
        for tool in [BridgeTool.sessionSearch, .sessionOrganize, .sessionQuestions, .sessionStart, .sessionSend, .sessionWait] {
            XCTAssertEqual(BridgeTool.named("mcp__nook__" + tool.rawValue), tool)
            XCTAssertTrue(BridgeLaunch.instructions.contains(tool.rawValue), tool.rawValue)
        }
    }
}
