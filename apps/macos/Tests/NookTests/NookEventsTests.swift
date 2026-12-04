import XCTest

/// Nook's events for outside agents (`NookEvents`): the `nook://events` resource, and outgoing webhooks' signing and retries.
final class NookEventsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ kind: NookEventKind = .sessionFinished, _ sequence: Int = 1) -> NookEvent {
        NookEvent(sequence: sequence, id: "e\(sequence)", kind: kind, at: now, sessionID: "run-1", title: "Fix login",
                  project: "nook", agent: "Codex", detail: nil, link: "nook://session/run-1")
    }

    // MARK: Log and resource

    func testTheLogKeepsTheNewestAndReadsFromACursor() {
        var log = NookEventLog()
        for index in 0..<(NookEventLog.capacity + 5) {
            log.append { NookEvent(sequence: $0, id: "\(index)", kind: index.isMultiple(of: 2) ? .sessionFinished : .sessionFailed, at: self.now) }
        }
        XCTAssertEqual(log.events.count, NookEventLog.capacity)
        XCTAssertEqual(log.events.first?.sequence, 6)
        XCTAssertEqual(log.since(203).map(\.sequence), [204, 205])
        XCTAssertEqual(log.since(200, kinds: [.sessionFailed]).map(\.sequence), [202, 204])
        XCTAssertEqual(log.since(0, limit: 3).count, 3)
    }

    func testTheResourceParsesItsAddress() {
        XCTAssertEqual(NookEventsResource.parse("nook://events")?.since, 0)
        let query = NookEventsResource.parse("nook://events?since=12&kinds=session.failed,nope")
        XCTAssertEqual(query?.since, 12)
        XCTAssertEqual(query?.kinds, [.sessionFailed])
        XCTAssertNil(NookEventsResource.parse("nook://session/1"))
        XCTAssertNil(NookEventsResource.parse("https://events"))
    }

    func testTheResourceGivesTheCursorToReadOnFrom() throws {
        var log = NookEventLog()
        log.append { NookEvent(sequence: $0, id: "a", kind: .sessionFinished, at: self.now, title: "One") }
        log.append { NookEvent(sequence: $0, id: "b", kind: .pullRequestChanged, at: self.now, pullRequest: "https://x/pull/1", state: "merged") }
        let text = try XCTUnwrap(NookEventsResource.text(log, address: "nook://events?since=1"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(body["cursor"] as? Int, 2)
        let events = body["events"] as? [[String: Any]]
        XCTAssertEqual(events?.count, 1)
        XCTAssertEqual(events?.first?["type"] as? String, "pull_request.changed")
        XCTAssertEqual(events?.first?["state"] as? String, "merged")
        // A cursor from before a restart of Nook: everything kept is new, and it says so.
        let restarted = try XCTUnwrap(NookEventsResource.text(log, address: "nook://events?since=99"))
        XCTAssertTrue(restarted.contains("\"restarted\":true"))
        XCTAssertNil(NookEventsResource.contents(log, address: "nook://other"))
    }

    func testTheRemoteMCPOffersTheResourceWithoutSubscriptions() async {
        let resources = BridgeRPC.Resources(list: [NookEventsResource.descriptor]) { uri in uri == NookEventsResource.uri ? "{}" : nil }
        let initialize = await BridgeRPC.response(to: ["id": 1, "method": "initialize"], resources: resources) { _, _ in .error("") }
        let capabilities = (initialize?["result"] as? [String: Any])?["capabilities"] as? [String: Any]
        XCTAssertEqual((capabilities?["resources"] as? [String: Bool])?["subscribe"], false)
        let list = await BridgeRPC.response(to: ["id": 2, "method": "resources/list"], resources: resources) { _, _ in .error("") }
        XCTAssertEqual(((list?["result"] as? [String: Any])?["resources"] as? [[String: Any]])?.first?["uri"] as? String, "nook://events")
        let read = await BridgeRPC.response(to: ["id": 3, "method": "resources/read", "params": ["uri": "nook://events"]],
                                            resources: resources) { _, _ in .error("") }
        XCTAssertEqual((((read?["result"] as? [String: Any])?["contents"] as? [[String: Any]])?.first)?["text"] as? String, "{}")
        let missing = await BridgeRPC.response(to: ["id": 4, "method": "resources/read", "params": ["uri": "nook://x"]],
                                               resources: resources) { _, _ in .error("") }
        XCTAssertNotNil(missing?["error"])
        // An agent's own bridge offers no resources.
        let plain = await BridgeRPC.response(to: ["id": 5, "method": "resources/list"]) { _, _ in .error("") }
        XCTAssertEqual((plain?["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testAPullRequestEventIsAStateOrAnOutcome() {
        XCTAssertTrue(NookEventRules.pullRequestChanged(oldState: "open", newState: "merged", oldChecks: "success", newChecks: "success"))
        XCTAssertTrue(NookEventRules.pullRequestChanged(oldState: "open", newState: "open", oldChecks: "pending", newChecks: "failure"))
        XCTAssertFalse(NookEventRules.pullRequestChanged(oldState: "open", newState: "open", oldChecks: "failure", newChecks: "pending"))
        XCTAssertFalse(NookEventRules.pullRequestChanged(oldState: "open", newState: "open", oldChecks: "success", newChecks: "success"))
    }

    // MARK: Webhooks

    func testOnlyHTTPSOrThisMacIsAnAddress() {
        XCTAssertTrue(OutgoingWebhook.isValidURL("https://hooks.example.com/nook"))
        XCTAssertTrue(OutgoingWebhook.isValidURL("http://localhost:8080/hook"))
        XCTAssertFalse(OutgoingWebhook.isValidURL("http://example.com/hook"))
        XCTAssertFalse(OutgoingWebhook.isValidURL("https://user:pass@example.com"))
        XCTAssertFalse(OutgoingWebhook.isValidURL("ftp://example.com"))
        let hook = OutgoingWebhook(id: "h", name: "n", url: "https://x", events: [.sessionFailed])
        XCTAssertTrue(hook.wants(.sessionFailed))
        XCTAssertFalse(hook.wants(.sessionFinished))
        var off = hook
        off.enabled = false
        XCTAssertFalse(off.wants(.sessionFailed))
    }

    func testThePayloadSaysWhatHappenedWithoutEmptyFields() throws {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: OutgoingWebhookPayload.body(event())) as? [String: Any])
        XCTAssertEqual(body["type"] as? String, "session.finished")
        XCTAssertEqual(body["session_id"] as? String, "run-1")
        XCTAssertEqual(body["at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertNil(body["detail"])
        XCTAssertNil(body["pull_request"])
    }

    func testTheSignatureIsHMACOverTimestampAndBody() {
        // RFC 4231, test case 2: the HMAC underneath.
        XCTAssertEqual(WebhookHex.encode(PureHMAC.sha256(key: Data("Jefe".utf8), message: Data("what do ya want for nothing?".utf8))),
                       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        let body = Data(#"{"a":1}"#.utf8)
        let signature = OutgoingWebhookSigning.signature(secret: "s", timestamp: 1_800_000_000, body: body)
        XCTAssertEqual(signature, "sha256=" + WebhookHex.encode(PureHMAC.sha256(key: Data("s".utf8), message: Data("1800000000.".utf8) + body)))
        let headers = OutgoingWebhookSigning.headers(secret: "s", event: event(), delivery: "d1", body: body, now: now)
        XCTAssertEqual(headers["X-Nook-Signature"], signature)
        XCTAssertEqual(headers["X-Nook-Timestamp"], "1800000000")
        XCTAssertEqual(headers["X-Nook-Event"], "session.finished")
        XCTAssertEqual(headers["X-Nook-Delivery"], "d1")
        XCTAssertNil(OutgoingWebhookSigning.headers(secret: "", event: event(), delivery: "d", body: body, now: now)["X-Nook-Signature"])
    }

    func testAReceiverAcceptsOnlyAFreshMatchingSignature() {
        let body = Data("{}".utf8)
        let signature = OutgoingWebhookSigning.signature(secret: "s", timestamp: 1_800_000_000, body: body)
        XCTAssertTrue(OutgoingWebhookSigning.verify(secret: "s", timestamp: "1800000000", body: body, signature: signature, now: now))
        XCTAssertFalse(OutgoingWebhookSigning.verify(secret: "t", timestamp: "1800000000", body: body, signature: signature, now: now))
        XCTAssertFalse(OutgoingWebhookSigning.verify(secret: "s", timestamp: "1800000000", body: Data("{ }".utf8), signature: signature, now: now))
        XCTAssertFalse(OutgoingWebhookSigning.verify(secret: "s", timestamp: "1800000000", body: body, signature: signature,
                                                     now: now.addingTimeInterval(OutgoingWebhookSigning.tolerance + 1)), "replayed")
    }

    func testFailedDeliveriesAreTriedAgainAFewTimes() {
        XCTAssertEqual(OutgoingWebhookRetry.maxAttempts, 5)
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 1, status: nil), 10)
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 2, status: 503), 60)
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 4, status: 500), 30 * 60)
        XCTAssertNil(OutgoingWebhookRetry.delay(afterAttempt: 5, status: 500), "given up")
        XCTAssertNil(OutgoingWebhookRetry.delay(afterAttempt: 1, status: 200), "delivered")
        XCTAssertNil(OutgoingWebhookRetry.delay(afterAttempt: 1, status: 404), "the request itself is wrong")
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 1, status: 429, retryAfter: 120), 120)
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 1, status: 429, retryAfter: 86_400), 30 * 60, "capped")
        XCTAssertEqual(OutgoingWebhookRetry.delay(afterAttempt: 3, status: 429, retryAfter: 1), 5 * 60, "never sooner than planned")
        XCTAssertTrue(OutgoingWebhookRetry.isRetryable(408))
    }

    func testTheDeliveryLogKeepsTheNewestPerHook() {
        var log = OutgoingDeliveryLog()
        for attempt in 1...(OutgoingDeliveryLog.perHook + 3) {
            log.add(OutgoingDeliveryRecord(id: "a\(attempt)", webhookID: "a", delivery: "d", kind: .sessionFinished, at: now,
                                          attempt: attempt, status: 500))
        }
        log.add(OutgoingDeliveryRecord(id: "b", webhookID: "b", delivery: "d", kind: .sessionFailed, at: now, attempt: 1, status: 204))
        XCTAssertEqual(log.records(for: "a").count, OutgoingDeliveryLog.perHook)
        XCTAssertEqual(log.records(for: "a").first?.attempt, OutgoingDeliveryLog.perHook + 3)
        XCTAssertTrue(log.records(for: "b").first?.delivered == true)
        log.forget("a")
        XCTAssertTrue(log.records(for: "a").isEmpty)
    }
}
