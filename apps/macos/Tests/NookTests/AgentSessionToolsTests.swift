import XCTest

/// The "Auto" access level per agent, restarting a session's agent, and side chats: the pure decisions behind them.
final class AgentSessionToolsTests: XCTestCase {
    // MARK: Auto access level

    func testMovingToAnotherAgentNeverWidensWhatASessionMayDo() {
        let withoutAuto: [PermissionPolicy] = [.ask, .acceptEdits, .bypass]
        XCTAssertEqual(PermissionPolicy.auto.steppedDown(within: withoutAuto), .acceptEdits)
        XCTAssertEqual(PermissionPolicy.bypass.steppedDown(within: withoutAuto), .bypass)
        XCTAssertEqual(PermissionPolicy.acceptEdits.steppedDown(within: [.ask, .bypass]), .ask)
        XCTAssertEqual(PermissionPolicy.auto.steppedDown(within: []), .ask)
    }

    func testAutoIsOfferedOnlyWhereTheAgentHasItsOwnReviewer() {
        for provider in RunProvider.allCases {
            let offered = provider.capabilities.policies.contains(.auto)
            switch provider {
            // Antigravity: its own reviewer mode where the account offers it, else edits only (`AntigravityAcp.mode`).
            case .claude, .codex, .antigravity: XCTAssertTrue(offered, provider.rawValue)
            case .gemini, .opencode, .cursor, .grok, .pi, .acp: XCTAssertFalse(offered, provider.rawValue)
            }
        }
    }

    func testAutoRanksBetweenEditsAndEverything() {
        XCTAssertEqual(PermissionPolicy.allCases.sorted { $0.rank < $1.rank }, [.ask, .acceptEdits, .auto, .bypass])
        XCTAssertEqual(PermissionPolicy.allCases.filter(\.isUnattendedSafe), [.ask, .acceptEdits],
                       "a phone-started or scheduled session never runs with a reviewer nobody watches")
    }

    func testAutoMapsToEachAgentsOwnMode() {
        XCTAssertEqual(AgentCommand.claudePermissionMode(mode: .agent, permission: .auto), "auto")
        XCTAssertEqual(AgentCommand.claudePermissionMode(mode: .plan, permission: .auto), "plan")
        XCTAssertEqual(AgentCommand.codexSandbox(mode: .agent, permission: .auto), "workspace-write")
        XCTAssertEqual(AgentCommand.geminiApprovalMode(mode: .agent, permission: .auto), "auto_edit",
                       "Gemini CLI has no reviewer: an old setting only edits")
    }

    func testCodexAutoRoutesApprovalsToItsReviewer() {
        let auto = CodexRPC.turnStartParams(threadID: "t", text: "x", cwd: "/w", model: "", mode: .agent, permission: .auto, planModel: nil)
        XCTAssertEqual(auto["approvalsReviewer"] as? String, "auto_review")
        XCTAssertEqual(auto["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual((auto["sandboxPolicy"] as? [String: Any])?["type"] as? String, "workspaceWrite")
        let plan = CodexRPC.turnStartParams(threadID: "t", text: "x", cwd: "/w", model: "", mode: .plan, permission: .auto, planModel: nil)
        XCTAssertEqual(plan["approvalsReviewer"] as? String, "user")
        for policy in [PermissionPolicy.ask, .acceptEdits, .bypass] {
            XCTAssertEqual(CodexRPC.reviewer(mode: .agent, permission: policy), "user", policy.rawValue)
        }
    }

    func testAutoAnswersOnlyEditsInNook() {
        XCTAssertTrue(LiveRights.coversClaude(tool: "Edit", permission: .auto, mode: .agent))
        XCTAssertFalse(LiveRights.coversClaude(tool: "Bash", permission: .auto, mode: .agent),
                       "what Claude Code's reviewer passes on is risky: you decide")
        XCTAssertFalse(LiveRights.coversCodex(.command, permission: .auto, mode: .agent))
        XCTAssertTrue(LiveRights.coversCodex(.fileChange, permission: .auto, mode: .agent))
    }

    func testDelegationAndSchedulesDoNotEscalateThroughAuto() {
        let all = PermissionPolicy.allCases
        XCTAssertEqual(DelegationPolicy.resolve(parentMode: .agent, parentPermission: .acceptEdits, mode: nil, permission: .auto,
                                                role: .implementation, offered: all), .failure(.escalation("rights")))
        XCTAssertEqual(try DelegationPolicy.resolve(parentMode: .agent, parentPermission: .auto, mode: nil, permission: nil,
                                                    role: .implementation, offered: all).get().permission, .auto)
        XCTAssertEqual(try DelegationPolicy.resolve(parentMode: .agent, parentPermission: .bypass, mode: nil, permission: .auto,
                                                    role: .implementation, offered: all).get().permission, .auto)
        if case .success = BridgeScheduleArguments.permission("auto", caller: .bypass) {
            XCTFail("a scheduled task never runs with auto rights")
        }
    }

    // MARK: Restart agent

    func testRestartResumesWhereTheAgentCan() {
        XCTAssertEqual(AgentRestart.plan(hasConversation: false, canResume: true), .fresh)
        XCTAssertEqual(AgentRestart.plan(hasConversation: true, canResume: true), .resume)
        XCTAssertEqual(AgentRestart.plan(hasConversation: true, canResume: nil), .resume,
                       "unknown: try, the agent's own 'session gone' answer still carries the conversation over")
        XCTAssertEqual(AgentRestart.plan(hasConversation: true, canResume: false), .summary)
    }

    func testEveryAgentAnswersHowItResumes() {
        for provider in RunProvider.allCases {
            let native = AgentRestart.resumesNatively(provider)
            if provider.usesACP {
                XCTAssertNil(native, "\(provider.rawValue) says it in its initialize answer")
            } else {
                XCTAssertEqual(native, true, provider.rawValue)
            }
        }
    }

    // MARK: Side chats

    func testSideChatCommands() {
        XCTAssertEqual(SideChat.question(in: "/btw why is the test slow?"), "why is the test slow?")
        XCTAssertEqual(SideChat.question(in: "  /side  look at the parser \n"), "look at the parser")
        XCTAssertEqual(SideChat.question(in: "/BTW x"), "x")
        XCTAssertEqual(SideChat.question(in: "/btw"), "")
        XCTAssertNil(SideChat.question(in: "/btwx hello"), "another command")
        XCTAssertNil(SideChat.question(in: "by the way /btw"))
        XCTAssertNil(SideChat.question(in: "/fork"))
        let names = AgentCommands.commands(for: .gemini, hasProject: true).map(\.name)
        XCTAssertTrue(names.contains("btw") && names.contains("side"), "every agent gets a side chat")
        XCTAssertFalse(AgentCommands.commands(for: .claude, hasProject: true, surface: .chat).contains { $0.name == "btw" })
    }

    func testSideChatStartsFromTheLastFinishedTurn() {
        let events = [RunEvent(kind: .user, text: "first"), RunEvent(kind: .assistant, text: "done"),
                      RunEvent(kind: .user, text: "second"), RunEvent(kind: .tool, text: "make test")]
        XCTAssertEqual(SideChat.cutoff(events: events, turnRunning: false), 4)
        XCTAssertEqual(SideChat.cutoff(events: events, turnRunning: true), 2, "the running turn is not finished")
        XCTAssertEqual(SideChat.cutoff(events: [], turnRunning: true), 0)
    }

    func testSideChatCopiesTheConversationOnlyWhereTheAgentCanForkAtATurn() {
        let mark = ConversationMark(session: "s1", provider: .claude, turns: 2, head: "uuid-7")
        XCTAssertEqual(SideChat.start(provider: .claude, session: "s1", turnRunning: false, lastFinished: mark), .nativeCopy)
        XCTAssertEqual(SideChat.start(provider: .claude, session: "s1", turnRunning: true, lastFinished: mark),
                       .nativeCopyAt(session: "s1", head: "uuid-7"))
        XCTAssertEqual(SideChat.start(provider: .claude, session: "s1", turnRunning: true, lastFinished: nil), .summary,
                       "no mark of the last finished turn: a summary")
        XCTAssertEqual(SideChat.start(provider: .claude, session: nil, turnRunning: false, lastFinished: nil), .summary)
        for provider in RunProvider.allCases where !provider.capabilities.nativeFork {
            XCTAssertEqual(SideChat.start(provider: provider, session: "s1", turnRunning: false, lastFinished: mark), .summary,
                           provider.rawValue)
        }
    }

    func testSideChatsAreListedOnlyWithTheirParent() {
        let parent = session(), other = session()
        var side = session()
        side.lineage = RunLineage(kind: .side, parentID: parent.id, atEvent: 3)
        var fork = session()
        fork.lineage = RunLineage(kind: .fork, parentID: UUID(), atEvent: 1)
        XCTAssertEqual(SideChat.listed([parent, side, other, fork]).map(\.id), [parent.id, side.id, other.id, fork.id])
        XCTAssertEqual(SideChat.listed([side, other]).map(\.id), [other.id], "never on its own")
        XCTAssertEqual(SideChat.children(of: parent.id, in: [parent, side, fork]).map(\.id), [side.id])
        XCTAssertTrue(side.lineage!.bringsBack)
        XCTAssertFalse(RunLineage(kind: .comparison, parentID: parent.id, atEvent: 0).bringsBack)
        XCTAssertEqual(side.lineage?.labelKey, "lineage.sideOf")
    }

    /// The tables kept per change of the session list say what sorting and filtering the sessions themselves said.
    func testRunTablesMatchSortingAndFilteringTheSessions() {
        let now = Date()
        var runs: [WorkspaceRun] = []
        for offset in [30, 10, 50, 20, 40] {
            var run = session()
            run.updatedAt = now.addingTimeInterval(-Double(offset))
            run.createdAt = now.addingTimeInterval(-Double(offset))
            runs.append(run)
        }
        runs[2].archived = true
        let parent = runs[0].id
        runs[1].delegation = DelegationLink(parentID: parent, key: "a", depth: 1, role: .general, wake: false)
        runs[2].delegation = DelegationLink(parentID: parent, key: "b", depth: 1, role: .general, wake: false)
        runs[3].lineage = RunLineage(kind: .side, parentID: parent, atEvent: 1)
        runs[4].lineage = RunLineage(kind: .side, parentID: parent, atEvent: 2)
        let tables = RunTables(runs)

        let sorted = runs.filter { !$0.archived }.sorted { $0.updatedAt > $1.updatedAt }.map(\.id)
        XCTAssertEqual(tables.newest.map { runs[$0].id }, sorted, "newest first, archived ones left out")
        XCTAssertEqual(tables.delegated[parent]?.map { runs[$0].id }, runs.filter { $0.delegation?.parentID == parent }.map(\.id),
                       "every delegated task, archived ones too, in list order")
        XCTAssertEqual(tables.sideChats[parent]?.map { runs[$0].id }, SideChat.children(of: parent, in: runs).map(\.id))
        XCTAssertNil(tables.delegated[runs[1].id])
        XCTAssertEqual(tables.comparisons, [:])
        runs[1].lineage = RunLineage(kind: .comparison, parentID: parent, atEvent: 0)
        runs[2].lineage = RunLineage(kind: .comparison, parentID: parent, atEvent: 0)
        XCTAssertEqual(RunTables(runs).comparisons, [parent: 2], "archived ones count too")
    }

    func testSessionChangeRoutingForRuns() {
        let parent = session()
        var child = session()
        child.delegation = DelegationLink(parentID: parent.id, key: "a", depth: 1, role: .general, wake: false)
        var side = session()
        side.lineage = RunLineage(kind: .side, parentID: parent.id, atEvent: 1)
        let other = session()

        let base = [parent, child, side, other]
        let positions = Dictionary(uniqueKeysWithValues: base.enumerated().map { ($0.element.id, $0.offset) })

        // Fast path 1: in-place mutation of an unrelated session notifies no watched session.
        var editOther = base
        editOther[3].updatedAt = Date().addingTimeInterval(60)
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, child.id], old: base, new: editOther,
                                                                 changedIndices: [3], oldPositions: positions), [])

        // Fast path 1: editing a child notifies the child and its watched parent, not an unrelated session.
        var editChild = base
        editChild[1].status = .running
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, other.id], old: base, new: editChild,
                                                                 changedIndices: [1], oldPositions: positions), [parent.id])

        // Fast path 1: editing the parent notifies the parent and its watched child/side-chat.
        var editParent = base
        editParent[0].title = "renamed"
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [child.id, side.id, other.id], old: base, new: editParent,
                                                                 changedIndices: [0], oldPositions: positions), [child.id, side.id])

        // Fast path 1: reparenting notifies both old and new parents.
        var reparent = base
        reparent[1].delegation = DelegationLink(parentID: other.id, key: "a", depth: 1, role: .general, wake: false)
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, other.id], old: base, new: reparent,
                                                                 changedIndices: [1], oldPositions: positions), [parent.id, other.id])

        // Fast path 2: inserting an unrelated session at index 0 notifies nobody.
        let insertedOther = [session()] + base
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, other.id], old: base, new: insertedOther,
                                                                 oldPositions: positions), [])

        // Fast path 2: inserting a child at index 0 notifies its watched parent only.
        var newChild = session()
        newChild.lineage = RunLineage(kind: .fork, parentID: parent.id, atEvent: 2)
        let insertedChild = [newChild] + base
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, other.id], old: base, new: insertedChild,
                                                                 oldPositions: positions), [parent.id])

        // Fallback: deleting a child notifies its watched parent only.
        let deletedChild = [parent, side, other]
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, other.id], old: base, new: deletedChild,
                                                                 oldPositions: positions), [parent.id])

        // Fallback: deleting an unrelated session notifies nobody.
        let deletedOther = [parent, child, side]
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, child.id], old: base, new: deletedOther,
                                                                 oldPositions: positions), [])

        // Fallback: direct mutation without changedIndices still notifies watched self and child.
        XCTAssertEqual(SessionChangeRouting.affectedByRunsChange(watched: [parent.id, child.id, other.id], old: base, new: editParent),
                       [parent.id, child.id])
    }

    func testSessionChangeRoutingForMapsAndSets() {
        let parent = UUID()
        let child = UUID()
        let other = UUID()
        let parentsOf: (UUID) -> [UUID] = { $0 == child ? [parent] : [] }

        // Per-session dictionary (including Optional value like contextBreakdownMissing: [UUID: Int?]).
        let oldMissing: [UUID: Int?] = [parent: nil]
        let newMissing: [UUID: Int?] = [parent: 42, other: nil]
        XCTAssertEqual(SessionChangeRouting.affectedByDictionaryChange(watched: [parent, child], old: oldMissing, new: newMissing), [parent])
        XCTAssertEqual(SessionChangeRouting.affectedByDictionaryChange(watched: [child], old: oldMissing, new: newMissing), [])

        // Per-session set.
        XCTAssertEqual(SessionChangeRouting.affectedBySetChange(watched: [parent, child], old: [other], new: [other, child]), [child])

        // Sparse map with parent/child propagation: child change wakes parent, parent change wakes child, unrelated wakes nobody.
        XCTAssertEqual(SessionChangeRouting.affectedBySparseMapWithParents(watched: [parent, other], old: [:], new: [child: 1],
                                                                           parentsOf: parentsOf), [parent])
        XCTAssertEqual(SessionChangeRouting.affectedBySparseMapWithParents(watched: [child, other], old: [:], new: [parent: 1],
                                                                           parentsOf: parentsOf), [child])
        XCTAssertEqual(SessionChangeRouting.affectedBySparseMapWithParents(watched: [parent, child], old: [:], new: [other: 1],
                                                                           parentsOf: parentsOf), [])

        // Set with parent/child propagation (`subagentsWorking`).
        XCTAssertEqual(SessionChangeRouting.affectedBySetWithParents(watched: [parent, other], old: [], new: [child],
                                                                     parentsOf: parentsOf), [parent])
        XCTAssertEqual(SessionChangeRouting.affectedBySetWithParents(watched: [child, other], old: [parent], new: [],
                                                                     parentsOf: parentsOf), [child])
        XCTAssertEqual(SessionChangeRouting.affectedBySetWithParents(watched: [parent, child], old: [], new: [other],
                                                                     parentsOf: parentsOf), [])

        // String-keyed map (`quickGitProgress`, `folderPullRequests`).
        let keysFor: (UUID) -> [String] = { id in
            id == parent ? [parent.uuidString, "/repo/a"] : [id.uuidString, "/repo/b"]
        }
        XCTAssertEqual(SessionChangeRouting.affectedByStringMap(watched: [parent, child], old: [:], new: ["/repo/a": "ok"],
                                                                keysFor: keysFor), [parent])
        XCTAssertEqual(SessionChangeRouting.affectedByStringMap(watched: [parent, child], old: [:], new: ["/repo/c": "ok"],
                                                                keysFor: keysFor), [])
    }

    private func session() -> WorkspaceRun {
        WorkspaceRun(id: UUID(), title: "t", task: "t", provider: .claude, profileID: "p", model: "", resolvedModel: nil,
                     mode: .agent, permission: .acceptEdits, isolation: .folder, projectPath: "/w", workingDirectory: "/w",
                     repoRoot: nil, branch: nil, baseBranch: nil, worktreePath: nil, instructions: "", status: .completed,
                     statusDetail: nil, providerSessionID: nil, createdAt: Date(), updatedAt: Date(), archived: false,
                     usage: RunUsage(), turnStartedAt: nil, reviewedAt: nil, lastChangeAt: nil, changedFiles: nil)
    }
}
