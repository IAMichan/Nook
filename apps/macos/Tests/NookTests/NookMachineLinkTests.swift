import XCTest

/// The live connection to a Nook computer (`NookMachineLinks`) as Settings › Machines shows it: its status, what runs
/// there, and why it cannot be reached.
final class NookMachineLinkTests: XCTestCase {
    private let lan = CompanionRoute(host: "10.19.201.182", port: 53556)
    private let relay = CompanionRoute.viaRelay("https://relay.example.com")

    private func session(_ id: String, _ attention: String, items: Int = 0) -> SessionDigest {
        let item = SessionDigest.Item(id: "i", kind: .approval, title: "", detail: "", canAllow: true, options: [])
        return SessionDigest(id: id, title: id, agent: "Claude", attention: attention, folder: "f", branch: nil, updated: 0,
                             excerpt: "", items: Array(repeating: item, count: items))
    }

    func testThePhaseSaysWhetherAndHowItIsConnected() {
        var state = NookMachineLinkState()
        XCTAssertFalse(state.isConnected)
        XCTAssertEqual(NookMachineLiveText.statusText(state), tr("nookMachine.live.connecting"))
        state.phase = .offline
        XCTAssertEqual(NookMachineLiveText.statusText(state), tr("nookMachine.live.offline"))
        state.phase = .connected(lan)
        XCTAssertTrue(state.isConnected)
        XCTAssertEqual(state.route, lan)
        XCTAssertEqual(NookMachineLiveText.statusText(state), tr("nookMachine.live.connected", tr("nookMachine.live.route.lan")))
    }

    func testTheRouteIsNamed() {
        XCTAssertEqual(NookMachineLiveText.routeName(lan), tr("nookMachine.live.route.lan"))
        XCTAssertEqual(NookMachineLiveText.routeName(relay), tr("nookMachine.live.route.relay"))
    }

    func testWhatRunsThereCountsWorkAndWaiting() {
        XCTAssertEqual(NookMachineLiveText.sessions([]), tr("nookMachine.live.noSessions"))
        XCTAssertEqual(NookMachineLiveText.sessions([session("a", "idle")]), tr("nookMachine.live.noSessions"))
        let text = NookMachineLiveText.sessions([session("a", "working"), session("b", "working"), session("c", "approval", items: 1)])
        XCTAssertEqual(text, tr("nookMachine.live.working", 2) + " · " + tr("nookMachine.live.needYou", 1))
    }

    /// Nook closed on the PC: nothing at its address, and its relay room empty.
    func testAnEmptyRelayRoomSaysNookIsClosedThere() {
        let result = CompanionDiagnosis.diagnose(.init(online: true, probes: [.init(route: lan, outcome: .unreachable),
                                                                             .init(route: relay, outcome: .closed(code: CompanionDiagnosis.relayMacOffline))]))
        XCTAssertEqual(result.cause, .macNotOnRelay)
        XCTAssertEqual(NookMachineLiveText.headline(result.cause, name: "LaptopMichan"), tr("nookMachine.cause.notOnRelay", "LaptopMichan"))
        let steps = result.steps.compactMap { NookMachineLiveText.step($0, name: "LaptopMichan") }
        XCTAssertFalse(steps.isEmpty)
    }

    /// Without a relay, a PC that does not answer on this network points at Windows Firewall among the steps.
    func testNoAnswerOnTheNetworkMentionsTheFirewall() {
        let result = CompanionDiagnosis.diagnose(.init(online: true, probes: [.init(route: lan, outcome: .unreachable)]))
        XCTAssertEqual(result.cause, .notOnLocalNetwork)
        let steps = result.steps.compactMap { NookMachineLiveText.step($0, name: "PC") }
        XCTAssertTrue(steps.contains(tr("nookMachine.step.firewall", "PC")), "\(result.steps)")
    }

    /// Every cause and step has words.
    func testEveryCauseAndStepIsWorded() throws {
        // The portable harness (scripts/core-tests.sh) answers tr() with the key.
        if tr("nookMachine.live.offline") == "nookMachine.live.offline" { throw XCTSkip("needs the translations") }
        let causes: [CompanionDiagnosis.Cause] = [.connected, .deviceOffline, .macTooOld, .phoneTooOld, .clockSkew, .rateLimited,
                                                  .notPaired, .keyMismatch, .macNotOnRelay, .relayFull, .relayUnreachable,
                                                  .tailnetSilent, .notOnLocalNetwork, .macSilent, .notChecked]
        for cause in causes {
            let text = NookMachineLiveText.headline(cause, name: "PC")
            XCTAssertFalse(text.isEmpty || text.hasPrefix("nookMachine."), "\(cause)")
        }
        let steps: [CompanionDiagnosis.Step] = [.connectDevice, .updateMac, .updateApp, .setClocks, .waitAMinute, .pairAgain, .wakeMac,
                                                .openNookOnMac, .checkRelayOnMac, .keepMacAwake, .checkInternet, .turnOnTailscale,
                                                .sameWiFi, .setUpAway]
        for step in steps {
            let text = NookMachineLiveText.step(step, name: "PC") ?? ""
            XCTAssertFalse(text.isEmpty || text.hasPrefix("nookMachine."), "\(step)")
        }
    }
}

/// The sessions in Nook on another computer as rows of this Mac's list (`NookRemoteSessions`).
final class NookRemoteSessionTests: XCTestCase {
    private func digest(_ id: String, attention: String, items: [SessionDigest.Item] = [], updated: Double = 0) -> SessionDigest {
        SessionDigest(id: id, title: "", agent: "Claude Code", attention: attention, folder: "C:\\code\\shop", branch: nil,
                      updated: updated, excerpt: "", items: items)
    }

    func testAListIDKeepsTheSessionsOwnColons() {
        let id = NookRemoteSessionID.make(machine: "f639eca7", session: "run:1234")
        XCTAssertEqual(id, "nook:f639eca7:run:1234")
        XCTAssertEqual(NookRemoteSessionID.parse(id)?.machine, "f639eca7")
        XCTAssertEqual(NookRemoteSessionID.parse(id)?.session, "run:1234")
        XCTAssertNil(NookRemoteSessionID.parse("run:1234"))
        XCTAssertNil(NookRemoteSessionID.parse("nook:only"))
    }

    func testWhatWaitsComesFromTheItemsFirst() {
        let approval = SessionDigest.Item(id: "a", kind: .approval, title: "Run npm test", detail: "", canAllow: true, options: [])
        let question = SessionDigest.Item(id: "q", kind: .question, title: "Which?", detail: "", canAllow: false, options: [])
        XCTAssertEqual(NookRemoteSession.status(digest("1", attention: "working", items: [approval])), .waiting)
        XCTAssertEqual(NookRemoteSession.status(digest("1", attention: "working", items: [question])), .input)
        XCTAssertEqual(NookRemoteSession.status(digest("1", attention: "working")), .working)
        XCTAssertEqual(NookRemoteSession.status(digest("1", attention: "ready")), .finished)
        XCTAssertEqual(NookRemoteSession.status(digest("1", attention: "idle")), .idle)
    }

    func testAnOfflineMachinesSessionsAreLeftOut() {
        var online = NookMachineLinkState()
        online.phase = .reconnecting
        online.sessions = [digest("old", attention: "idle", updated: 1), digest("new", attention: "working", updated: 2)]
        var offline = NookMachineLinkState()
        offline.phase = .offline
        offline.sessions = [digest("x", attention: "working")]
        let all = NookRemoteSession.all(states: ["m1": online, "m2": offline], names: ["m1": "LaptopMichan"])
        XCTAssertEqual(all.map(\.digest.id), ["new", "old"])
        XCTAssertEqual(all.first?.machineName, "LaptopMichan")
        XCTAssertEqual(all.first?.folderName, "shop")
    }
}

/// A new session on another computer from the composer's choices (`NookRemoteLaunch`).
final class NookRemoteLaunchTests: XCTestCase {
    private let options = LaunchOptions(
        agents: [LaunchOptions.Agent(id: "claude", name: "Claude Code", canPlan: true,
                                     models: [LaunchOptions.Model(id: "opus", name: "Opus")],
                                     permissions: [LaunchOptions.Model(id: "acceptEdits", name: "Edits")]),
                 LaunchOptions.Agent(id: "codex", name: "Codex", canPlan: false)],
        projects: [LaunchOptions.Project(path: "C:\\code\\shop", name: "shop", canWorktree: true),
                   LaunchOptions.Project(path: "C:\\code\\site", name: "site", canWorktree: false)],
        defaultAgent: "codex", defaultProject: "C:\\code\\site", defaultPlan: false, defaultWorktree: false)

    func testTheFolderIsFoundByPathThenNameThenThisMacsProject() {
        var choice = NookRemoteLaunch.Choice(agent: "claude", folder: "c:/code/shop/", task: "")
        XCTAssertEqual(NookRemoteLaunch.project(choice, in: options)?.name, "shop")
        choice.folder = "~"
        choice.localProject = "/Users/me/code/Shop"
        XCTAssertEqual(NookRemoteLaunch.project(choice, in: options)?.name, "shop")
        choice.localProject = "/Users/me/code/other"
        XCTAssertEqual(NookRemoteLaunch.project(choice, in: options)?.name, "site", "its default")
    }

    func testOnlyWhatThatComputerOffersGoesAlong() {
        let choice = NookRemoteLaunch.Choice(agent: "claude", model: "sonnet", plan: true, worktree: true,
                                             permission: "bypassPermissions", folder: "shop", task: "Fix it")
        let request = NookRemoteLaunch.request(choice, options: options)
        XCTAssertEqual(request?.agent, "claude")
        XCTAssertEqual(request?.project, "C:\\code\\shop")
        XCTAssertNil(request?.model, "a model it does not offer keeps its default")
        XCTAssertNil(request?.permission, "never more access than it offers")
        XCTAssertEqual(request?.plan, true)
        XCTAssertEqual(request?.worktree, true)
        XCTAssertEqual(request?.task, "Fix it")
    }

    func testAnAgentItDoesNotHaveFallsBackToItsDefault() {
        let choice = NookRemoteLaunch.Choice(agent: "gemini", plan: true, worktree: true, folder: "site", task: "x")
        let request = NookRemoteLaunch.request(choice, options: options)
        XCTAssertEqual(request?.agent, "codex")
        XCTAssertEqual(request?.plan, false, "codex cannot plan")
        XCTAssertEqual(request?.worktree, false, "site is no repository")
        XCTAssertNil(NookRemoteLaunch.request(choice, options: LaunchOptions(agents: [], projects: [], defaultAgent: nil, defaultProject: nil, defaultPlan: false, defaultWorktree: false)))
    }
}
