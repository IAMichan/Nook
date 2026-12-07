import XCTest

final class CompanionRoutesTests: XCTestCase {
    private let key = Data((0..<32).map { UInt8($0) })

    func testClassifiesAddresses() {
        XCTAssertEqual(CompanionAddress.classify("127.0.0.1"), .loopback)
        XCTAssertEqual(CompanionAddress.classify("localhost"), .loopback)
        XCTAssertEqual(CompanionAddress.classify("192.168.1.20"), .lan)
        XCTAssertEqual(CompanionAddress.classify("10.0.0.5"), .lan)
        XCTAssertEqual(CompanionAddress.classify("172.20.1.1"), .lan)
        XCTAssertEqual(CompanionAddress.classify("172.32.1.1"), .internet)
        XCTAssertEqual(CompanionAddress.classify("Michaels-Mac.local"), .lan)
        XCTAssertEqual(CompanionAddress.classify("100.101.102.103"), .vpn, "the shared space is only Tailscale when the Mac says so")
        XCTAssertEqual(CompanionAddress.classify("mac.tail1234.ts.net"), .tailnet)
        XCTAssertEqual(CompanionAddress.classify("fd7a:115c:a1e0::1"), .tailnet)
        XCTAssertEqual(CompanionAddress.classify("fe80::1"), .lan)
        XCTAssertEqual(CompanionAddress.classify("example.com"), .internet)
        XCTAssertEqual(CompanionAddress.classify("8.8.8.8"), .internet)
        XCTAssertNil(CompanionAddress.ipv4("1.2.3"))
        XCTAssertNil(CompanionAddress.ipv4("1.2.3.256"))
        XCTAssertNil(CompanionAddress.ipv4("1.2.+3.4"))
    }

    func testPairingLinkCarriesAlternates() throws {
        let link = PairingLink(host: "mac.local", port: 49321, key: key, macName: "Mac",
                               alternates: ["192.168.1.20", "100.101.102.103"])
        let parsed = try XCTUnwrap(PairingLink.parse(try XCTUnwrap(link.url).absoluteString))
        XCTAssertEqual(parsed, link)
        // A bad or repeated alternate is left out; the link itself still works.
        let text = "nook://pair?h=mac.local&p=1&k=\(Base64URL.encode(key))&a=a%2Fb&a=MAC.local&a=10.0.0.2&a=10.0.0.2"
        XCTAssertEqual(PairingLink.parse(text)?.alternates, ["10.0.0.2"])
    }

    func testInitialRoutesPutTheLocalNetworkFirst() {
        let link = PairingLink(host: "mac.local", port: 5000, key: key, macName: "Mac",
                               alternates: ["100.101.102.103", "192.168.1.20"])
        let routes = CompanionRoutes.initial(from: link)
        XCTAssertEqual(routes.map(\.host), ["mac.local", "192.168.1.20", "100.101.102.103"])
        XCTAssertEqual(routes.map(\.learned), [false, true, true])
    }

    func testMergeFollowsWhatTheMacReports() throws {
        let saved = [CompanionRoute(host: "mac.local", port: 5000),
                     CompanionRoute(host: "192.168.1.20", port: 5000, learned: true)]
        // The Mac moved to another Wi-Fi network and has Tailscale now; it also listens on another port.
        let reported = [CompanionEndpoint(host: "mac.local", port: 5001, tailnet: false),
                        CompanionEndpoint(host: "10.0.0.7", port: 5001, tailnet: false),
                        CompanionEndpoint(host: "100.101.102.103", port: 5001, tailnet: true),
                        CompanionEndpoint(host: "127.0.0.1", port: 5001, tailnet: false)]
        let merged = try XCTUnwrap(CompanionRoutes.merge(saved, reported: reported))
        XCTAssertEqual(merged.map(\.host), ["mac.local", "10.0.0.7", "100.101.102.103"])
        XCTAssertEqual(Set(merged.map(\.port)), [5001])
        XCTAssertEqual(merged.last?.kind, .tailnet)
        XCTAssertNil(CompanionRoutes.merge(merged, reported: reported), "nothing changed")
    }

    func testMergeNeverDropsWhatWasPaired() throws {
        let saved = [CompanionRoute(host: "mac.local", port: 5000), CompanionRoute(host: "10.0.0.7", port: 5000, learned: true)]
        let merged = try XCTUnwrap(CompanionRoutes.merge(saved, reported: []))
        XCTAssertEqual(merged, [CompanionRoute(host: "mac.local", port: 5000)])
    }

    func testPickPrefersEarlierRoutes() {
        XCTAssertEqual(CompanionRoutes.pick([true, nil], headStartPassed: false), .route(0))
        XCTAssertEqual(CompanionRoutes.pick([nil, true], headStartPassed: false), .wait, "the first route still has its head start")
        XCTAssertEqual(CompanionRoutes.pick([nil, true], headStartPassed: true), .route(1))
        XCTAssertEqual(CompanionRoutes.pick([false, true], headStartPassed: false), .route(1))
        XCTAssertEqual(CompanionRoutes.pick([false, nil, true], headStartPassed: true), .route(2))
        XCTAssertEqual(CompanionRoutes.pick([false, false], headStartPassed: true), .unreachable)
        XCTAssertEqual(CompanionRoutes.pick([false, nil], headStartPassed: true), .wait)
    }

    func testBackoffGrowsWithJitterUpToTheCap() {
        XCTAssertEqual(RetryBackoff.delay(failures: 1, random: 0), 1)
        XCTAssertEqual(RetryBackoff.delay(failures: 1, random: 1), 2)
        XCTAssertEqual(RetryBackoff.delay(failures: 3, random: 1), 8)
        XCTAssertEqual(RetryBackoff.delay(failures: 30, random: 1), RetryBackoff.cap)
        XCTAssertEqual(RetryBackoff.delay(failures: 30, random: 0), RetryBackoff.cap / 2)
    }

    func testAStableConnectionComesBackAtOnce() {
        XCTAssertEqual(RetryBackoff.afterStable(random: 0), 0.1, accuracy: 0.001)
        XCTAssertEqual(RetryBackoff.afterStable(random: 1), 0.4, accuracy: 0.001)
        XCTAssertLessThan(RetryBackoff.afterStable(random: 1), RetryBackoff.delay(failures: 1, random: 0))
    }

    func testOfflineShowsOnlyAfterTheGrace() {
        let start = Date()
        var grace = ConnectionGrace()
        // No live connection was lost: a failure shows at once, and waits are the plain backoff.
        XCTAssertNil(grace.remaining(at: start))
        XCTAssertEqual(grace.retryWait(8, at: start), 8)

        grace.lost(at: start)
        XCTAssertEqual(grace.remaining(at: start), CompanionTiming.offlineGrace)
        XCTAssertEqual(grace.retryWait(8, at: start), CompanionTiming.graceRetry, "tries again quickly while it lasts")
        XCTAssertEqual(grace.retryWait(0.3, at: start), 0.3)
        // A second failure does not move the start.
        grace.lost(at: start.addingTimeInterval(5))
        XCTAssertEqual(grace.remaining(at: start.addingTimeInterval(5)) ?? -1, CompanionTiming.offlineGrace - 5, accuracy: 0.001)
        XCTAssertEqual(grace.remaining(at: start.addingTimeInterval(CompanionTiming.offlineGrace + 1)), 0)
        XCTAssertEqual(grace.retryWait(8, at: start.addingTimeInterval(CompanionTiming.offlineGrace + 1)), 8)

        grace.end()
        XCTAssertNil(grace.remaining(at: start))
    }

    func testWakeupReplacesTheConnectionAfterARealBreak() {
        let now = Date()
        XCTAssertEqual(CompanionWakeup.onActive(backgroundedAt: nil, now: now), .probe)
        XCTAssertEqual(CompanionWakeup.onActive(backgroundedAt: now.addingTimeInterval(-3), now: now), .probe)
        XCTAssertEqual(CompanionWakeup.onActive(backgroundedAt: now.addingTimeInterval(-30), now: now), .reconnect)
    }

    func testCooldownHoldsARouteBack() {
        var cooldowns = RouteCooldowns()
        let route = CompanionRoute(host: "192.168.1.20", port: 1)
        let now = Date()
        XCTAssertTrue(cooldowns.allows(route, now: now))
        cooldowns.hold(route, now: now)
        XCTAssertFalse(cooldowns.allows(route, now: now.addingTimeInterval(60)))
        XCTAssertTrue(cooldowns.allows(route, now: now.addingTimeInterval(CompanionTiming.routeCooldown)))
    }

    func testOutboxKeepsOnlyMessagesAndExpires() {
        var outbox = CompanionOutbox()
        let now = Date()
        let message = CompanionRequest(id: "m1", sent: now.timeIntervalSince1970, op: .send, session: "s", text: "hi")
        XCTAssertTrue(outbox.enqueue(message, now: now))
        XCTAssertTrue(outbox.enqueue(message, now: now), "the same message once")
        XCTAssertFalse(outbox.enqueue(CompanionRequest(op: .decide, session: "s", item: "i", allow: true), now: now))
        XCTAssertEqual(outbox.entries.count, 1)
        XCTAssertEqual(outbox.waiting(for: "s").count, 1)

        let later = now.addingTimeInterval(120)
        let resent = CompanionOutbox.resend(outbox.entries[0], now: later)
        XCTAssertEqual(resent.id, "m1")
        XCTAssertEqual(resent.sent, later.timeIntervalSince1970)

        XCTAssertEqual(outbox.expire(now: now.addingTimeInterval(CompanionOutbox.maxAge + 1)).count, 1)
        XCTAssertTrue(outbox.entries.isEmpty)
    }

    func testReceiptsAnswerARepeatOnce() {
        var receipts = CommandReceipts()
        receipts.record("a", CompanionResponse(id: "a", ok: true, message: "sent"))
        receipts.record("b", .failure("b", .failed))
        receipts.record("c", .failure("c", .unknownSession))
        XCTAssertEqual(receipts.response(for: "a")?.message, "sent")
        XCTAssertNil(receipts.response(for: "b"), "a passing failure may be tried again")
        XCTAssertEqual(receipts.response(for: "c")?.error, .unknownSession)
        XCTAssertTrue(CommandReceipts.keeps(.send))
        XCTAssertFalse(CommandReceipts.keeps(.list))
        for i in 0..<(CommandReceipts.capacity + 5) { receipts.record("x\(i)", CompanionResponse(id: "x\(i)", ok: true)) }
        XCTAssertNil(receipts.response(for: "a"), "the oldest go first")
    }

    func testARepeatWhileTheFirstRunsWaitsForItsAnswer() {
        var receipts = CommandReceipts()
        let now = Date()
        XCTAssertEqual(receipts.begin("s1", now: now), .new)
        XCTAssertEqual(receipts.begin("s1", now: now), .running, "the same id while it is carried out")
        let answer = CompanionResponse(id: "s1", ok: true, message: "sent")
        receipts.finish("s1", answer, now: now)
        XCTAssertEqual(receipts.begin("s1", now: now.addingTimeInterval(5)), .answered(answer))
    }

    func testAPassingFailureOrARefusalIsForgotten() {
        var receipts = CommandReceipts()
        let now = Date()
        XCTAssertEqual(receipts.begin("b", now: now), .new)
        receipts.finish("b", .failure("b", .busy), now: now)
        XCTAssertEqual(receipts.begin("b", now: now), .new, "busy may be tried again with the same id")
        receipts.cancel("b")
        XCTAssertEqual(receipts.begin("b", now: now), .new, "refused before it ran: never carried out")
        receipts.finish("b", CompanionResponse(id: "b", ok: true), now: now)
        receipts.cancel("b")
        XCTAssertNotNil(receipts.response(for: "b", now: now), "an answer is not cancelled")
    }

    func testReceiptsOutliveTheOutboxButNotForever() {
        var receipts = CommandReceipts()
        let now = Date()
        receipts.record("m", CompanionResponse(id: "m", ok: true), now: now)
        XCTAssertGreaterThan(CommandReceipts.lifetime, CompanionOutbox.maxAge, "a message from the outbox is still recognised")
        XCTAssertNotNil(receipts.response(for: "m", now: now.addingTimeInterval(CompanionOutbox.maxAge)))
        XCTAssertNil(receipts.response(for: "m", now: now.addingTimeInterval(CommandReceipts.lifetime + 1)))
        XCTAssertEqual(receipts.begin("m", now: now.addingTimeInterval(CommandReceipts.lifetime + 1)), .new)
        XCTAssertEqual(receipts.count, 1, "the expired answer is gone, the new run is kept")
    }

    func testReceiptsDropTheLeastRecentlyUsed() {
        var receipts = CommandReceipts()
        let now = Date()
        receipts.record("keep", CompanionResponse(id: "keep", ok: true), now: now)
        receipts.record("drop", CompanionResponse(id: "drop", ok: true), now: now)
        for i in 0..<(CommandReceipts.capacity - 2) { receipts.record("x\(i)", CompanionResponse(id: "x\(i)", ok: true), now: now) }
        // Asking for "keep" again makes it the most recent; the next one pushes "drop" out instead.
        if case .answered = receipts.begin("keep", now: now) {} else { XCTFail("keep is answered") }
        receipts.record("new", CompanionResponse(id: "new", ok: true), now: now)
        XCTAssertNotNil(receipts.response(for: "keep", now: now))
        XCTAssertNil(receipts.response(for: "drop", now: now))
        XCTAssertEqual(receipts.count, CommandReceipts.capacity)
    }

    func testEverySideEffectIsKeptAndNoRead() {
        for op in [CompanionOp.send, .answer, .decide, .stop, .start, .ask, .inboxSend, .manage, .chatStop, .chatConfirm, .music,
                   .inboxMark, .register, .unregister, .liveActivity] {
            XCTAssertTrue(CommandReceipts.keeps(op), "\(op)")
        }
        for op in [CompanionOp.hello, .list, .options, .timeline, .chats, .chat, .home, .usage, .inbox, .inboxChat, .subscribe, .ping] {
            XCTAssertFalse(CommandReceipts.keeps(op), "\(op)")
        }
    }

    func testProbeTimeoutAdaptsToRouteKind() {
        XCTAssertEqual(CompanionTiming.probeTimeout(for: CompanionRoute(host: "192.168.1.10", port: 5000)),
                       CompanionTiming.probeTimeoutLAN)
        XCTAssertEqual(CompanionTiming.probeTimeout(for: CompanionRoute(host: "mac.local", port: 5000)),
                       CompanionTiming.probeTimeoutLAN)
        XCTAssertEqual(CompanionTiming.probeTimeout(for: CompanionRoute(host: "100.64.0.1", port: 5000, tailnet: true)),
                       CompanionTiming.probeTimeoutRemote)
        XCTAssertEqual(CompanionTiming.probeTimeout(for: .viaRelay("https://relay.example.com")),
                       CompanionTiming.probeTimeoutRemote)
        XCTAssertGreaterThan(CompanionTiming.probeTimeoutRemote, CompanionTiming.probeTimeoutLAN)
    }

    func testWakeupReplacementDelay() {
        XCTAssertEqual(CompanionWakeup.probe.replacementDelay, CompanionTiming.resumeReplacementAfter)
        XCTAssertEqual(CompanionWakeup.reconnect.replacementDelay, 0)
    }

    func testSilentRouteBackoffEscalatesCapsAndResets() {
        var backoff = SilentRouteBackoff()
        let lan = CompanionRoute(host: "192.168.1.10", port: 5000)
        let tail = CompanionRoute(host: "100.64.0.2", port: 5000, tailnet: true)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertTrue(backoff.allows(lan, now: t0))
        let first = backoff.recordSilent(lan, now: t0)
        XCTAssertEqual(first, CompanionTiming.betterRouteEvery)
        XCTAssertFalse(backoff.allows(lan, now: t0.addingTimeInterval(first - 1)))
        XCTAssertTrue(backoff.allows(lan, now: t0.addingTimeInterval(first)))
        XCTAssertTrue(backoff.allows(tail, now: t0), "backoff is tracked per route")

        let second = backoff.recordSilent(lan, now: t0.addingTimeInterval(first))
        XCTAssertEqual(second, CompanionTiming.betterRouteEvery * 2)

        var last = second
        var cursor = t0.addingTimeInterval(first + second)
        for _ in 0..<8 {
            last = backoff.recordSilent(lan, now: cursor)
            cursor = cursor.addingTimeInterval(last)
        }
        XCTAssertEqual(last, CompanionTiming.silentRouteMaxBackoff)

        backoff.recordAnswered(lan)
        XCTAssertTrue(backoff.allows(lan, now: t0))

        _ = backoff.recordSilent(lan, now: t0)
        _ = backoff.recordSilent(tail, now: t0)
        backoff.reset()
        XCTAssertTrue(backoff.allows(lan, now: t0))
        XCTAssertTrue(backoff.allows(tail, now: t0))
    }

    func testARequestThatFailedInPassingGetsThroughAgain() {
        var guardian = RequestGuard()
        let now = Date()
        let request = CompanionRequest(id: "f", sent: now.timeIntervalSince1970, op: .send, session: "s", text: "hi")
        XCTAssertNil(guardian.admit(request, now: now))
        XCTAssertFalse(CommandReceipts.settles(.failure("f", .busy)))
        XCTAssertTrue(CommandReceipts.settles(.failure("f", .unknownSession)))
        guardian.forget(request)
        XCTAssertNil(guardian.admit(request, now: now), "the outbox sends it again with the same id")
        XCTAssertEqual(guardian.admit(request, now: now), .replay)
    }

    func testRetryOfAKnownRequestIsAdmittedButStillChecked() {
        var guardian = RequestGuard()
        let now = Date()
        let request = CompanionRequest(id: "r", sent: now.timeIntervalSince1970, op: .send, session: "s", text: "hi")
        XCTAssertNil(guardian.admit(request, now: now))
        XCTAssertEqual(guardian.admit(request, now: now), .replay)
        XCTAssertNil(guardian.admitRetry(request, now: now))
        XCTAssertEqual(guardian.admitRetry(request, now: now.addingTimeInterval(120)), .stale)
    }

    func testSessionCommandReceiptsSurviveARestartAndKeepStaleStops() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nook-receipts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("command-receipts.json")
        let now = Date()

        var store = SessionCommandReceipts()
        let cmd = try XCTUnwrap(SessionCommand.phone("  req-1  ", turn: "turn-a"))
        XCTAssertEqual(cmd.id, "phone:req-1")
        XCTAssertEqual(cmd.turn, "turn-a")
        XCTAssertNil(SessionCommand.phone("   "))

        // A Stop meant for turn-a arrives after turn-b started: it does nothing and records .stale so a replay of it
        // can never stop turn-b either.
        XCTAssertFalse(SessionTurnCheck.applies(issuedFor: cmd.turn, current: "turn-b"))
        XCTAssertFalse(SessionTurnCheck.applies(issuedFor: cmd.turn, current: nil))
        XCTAssertTrue(SessionTurnCheck.applies(issuedFor: cmd.turn, current: "turn-a"))
        XCTAssertTrue(SessionTurnCheck.applies(issuedFor: nil, current: "turn-b"), "older phone without turn acts on what runs now")

        store.record(cmd.id, .stale, now: now)
        store.record(cmd.id, .stopped, now: now.addingTimeInterval(1))
        XCTAssertEqual(store.receipt(cmd.id, now: now)?.outcome, .stale, "a repeat keeps its first outcome")
        store.record("phone:start-1", .started, created: "run-99", now: now)

        SessionCommandReceipts.save(store.encoded(), to: file)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o600)

        let loaded = SessionCommandReceipts.load(from: file, now: now.addingTimeInterval(60))
        XCTAssertEqual(loaded.receipt(cmd.id, now: now)?.outcome, .stale)
        XCTAssertEqual(loaded.receipt("phone:start-1", now: now)?.created, "run-99")
        XCTAssertNil(loaded.receipt(cmd.id, now: now.addingTimeInterval(SessionCommandReceipts.lifetime + 1)))
    }
    /// A command is claimed on disk before it acts (`claimCommand`), with the outcome it most likely has, and settled
    /// after: a crash in between leaves the claim, so the phone's resend does nothing rather than act twice.
    func testAClaimedCommandIsSettledWithItsRealOutcome() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nook-receipts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("command-receipts.json")
        let now = Date()

        var store = SessionCommandReceipts()
        store.record("phone:stop-1", .stopped, now: now)
        // Nook crashed here: what is on disk is the claim, and a resend is answered with it.
        SessionCommandReceipts.save(store.encoded(), to: file)
        XCTAssertEqual(SessionCommandReceipts.load(from: file, now: now).receipt("phone:stop-1", now: now)?.outcome, .stopped)

        // Without a crash the real outcome replaces the claim; what a start made is kept with it.
        store.settle("phone:stop-1", .stale, now: now)
        XCTAssertEqual(store.receipt("phone:stop-1", now: now)?.outcome, .stale)
        store.settle("phone:start-2", .started, created: "run-7", now: now)
        XCTAssertEqual(store.receipt("phone:start-2", now: now)?.created, "run-7", "settling an unknown command records it")
        XCTAssertEqual(store.receipts.count, 2)
    }
}
