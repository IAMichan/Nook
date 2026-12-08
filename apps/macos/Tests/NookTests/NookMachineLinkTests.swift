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
