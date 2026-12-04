import Foundation

// Nook's events for agents outside Nook: a session finished, failed or needs you, and a pull request it watches changed
// state. An assistant reads them through the remote MCP as a resource (`nook://events`, `NookEventsResource`); a service of
// yours gets them pushed as outgoing webhooks you set up in Settings › Automation (`OutgoingWebhook`): an https address,
// the events it wants, and a secret (in the Keychain) that signs every delivery with HMAC-SHA256. A delivery that fails is
// tried again a few times (`OutgoingWebhookRetry`), and each try is in the hook's delivery log. Events say what happened
// and where, never what a session's timeline holds. Foundation only, tested in `NookEventsTests`. (Incoming webhooks,
// which start scheduled tasks, are `WebhookListener` and `ScheduleRule.webhook`.)

/// What can happen.
enum NookEventKind: String, CaseIterable, Codable, Sendable, Identifiable {
    /// A session's turn ended and it waits for your next message.
    case sessionFinished = "session.finished"
    /// A session's turn ended in an error (a usage limit too).
    case sessionFailed = "session.failed"
    /// A session waits on you: a question or an approval.
    case sessionNeedsAttention = "session.needs_attention"
    /// A pull request a session watches was merged, closed or reopened, or its checks changed outcome.
    case pullRequestChanged = "pull_request.changed"

    var id: String { rawValue }
}

/// One thing that happened, as an outside agent reads it.
struct NookEvent: Codable, Equatable, Sendable {
    /// Counts up for this run of Nook: the cursor a reader passes back (`NookEventLog.since`).
    var sequence: Int
    var id: String
    var kind: NookEventKind
    var at: Date
    /// The session (Nook's run id), its title, project folder name and agent.
    var sessionID: String?
    var title: String?
    var project: String?
    var agent: String?
    /// One line on what happened ("Waiting for your approval", "Checks failed"), never the agent's own words.
    var detail: String?
    /// A pull request event: its address, its state ("open", "merged", "closed") and checks ("success", "failure", "pending").
    var pullRequest: String?
    var state: String?
    var checks: String?
    /// `nook://` link that opens the session in Nook.
    var link: String?
}

/// When a change is an event.
enum NookEventRules {
    /// A pull request's state changed, or its checks reached another outcome (a run starting again, "pending", is not one).
    static func pullRequestChanged(oldState: String, newState: String, oldChecks: String, newChecks: String) -> Bool {
        if oldState != newState { return true }
        return oldChecks != newChecks && !newChecks.isEmpty && newChecks != "pending"
    }
}

/// The events of this run of Nook, newest last, kept in memory only and capped.
struct NookEventLog: Equatable, Sendable {
    static let capacity = 200
    private(set) var events: [NookEvent] = []
    private(set) var lastSequence = 0

    /// Adds one: it gets the next sequence number. Returns it as stored.
    @discardableResult
    mutating func append(_ make: (Int) -> NookEvent) -> NookEvent {
        lastSequence += 1
        let event = make(lastSequence)
        events.append(event)
        if events.count > Self.capacity { events.removeFirst(events.count - Self.capacity) }
        return event
    }

    /// The events after `cursor` (0: all kept), at most `limit`, oldest first, optionally of some kinds only.
    func since(_ cursor: Int, kinds: Set<NookEventKind>? = nil, limit: Int = 50) -> [NookEvent] {
        Array(events.filter { $0.sequence > cursor && (kinds?.contains($0.kind) ?? true) }.prefix(max(1, limit)))
    }
}

/// The remote MCP's `nook://events` resource: an assistant reads what happened since its cursor (`?since=12`), optionally
/// of some kinds (`&kinds=session.finished,session.needs_attention`). The relay carries one answer per request and no
/// stream, so the server offers resources without subscriptions; an assistant reads again, or you add a webhook.
enum NookEventsResource {
    static let uri = "nook://events"

    static var descriptor: [String: Any] {
        ["uri": uri, "name": "events", "title": "Nook events",
         "description": "What happened in Nook: sessions finished, failed or waiting on the user, and watched pull requests that changed. Read with ?since=<cursor> for what is new.",
         "mimeType": "application/json"]
    }

    static var template: [String: Any] {
        ["uriTemplate": uri + "{?since,kinds}", "name": "events-since", "title": "Nook events since a cursor",
         "mimeType": "application/json"]
    }

    /// The cursor and kinds a read asks for; nil for an address that is not this resource.
    static func parse(_ address: String) -> (since: Int, kinds: Set<NookEventKind>?)? {
        guard let components = URLComponents(string: address), components.scheme == "nook", components.host == "events",
              components.path.isEmpty || components.path == "/" else { return nil }
        let items = components.queryItems ?? []
        let since = items.first { $0.name == "since" }?.value.flatMap(Int.init) ?? 0
        let kinds = items.first { $0.name == "kinds" }?.value.map {
            Set($0.split(separator: ",").compactMap { NookEventKind(rawValue: $0.trimmingCharacters(in: .whitespaces)) })
        }
        return (max(0, since), kinds?.isEmpty == true ? nil : kinds)
    }

    /// The `resources/read` contents: the events and the cursor to pass next time.
    static func contents(_ log: NookEventLog, address: String) -> [String: Any]? {
        text(log, address: address).map { ["contents": [["uri": address, "mimeType": "application/json", "text": $0]]] }
    }

    /// The resource's JSON text for `address`; nil for an address that is not this resource.
    static func text(_ log: NookEventLog, address: String) -> String? {
        guard let query = parse(address) else { return nil }
        // A cursor past the last event is from before Nook restarted (the count starts again): everything kept is new.
        let restarted = query.since > log.lastSequence
        let limit = 50
        let events = log.since(restarted ? 0 : query.since, kinds: query.kinds, limit: limit)
        // A full page goes on from its last event; otherwise everything up to now was read.
        let cursor = events.count == limit ? (events.last?.sequence ?? log.lastSequence) : log.lastSequence
        var body: [String: Any] = ["cursor": cursor, "events": events.map(OutgoingWebhookPayload.object)]
        if restarted { body["restarted"] = true }
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// One outgoing webhook, as Settings keeps it. Its secret is in the Keychain (`secretAccount`), never here.
struct OutgoingWebhook: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var url: String
    var events: [NookEventKind]
    var enabled = true

    var secretAccount: String { "webhook.outgoing." + id }

    func wants(_ kind: NookEventKind) -> Bool { enabled && events.contains(kind) }

    /// An https address, or http to this Mac (a service of your own on localhost); no credentials in it.
    static func isValidURL(_ text: String) -> Bool {
        guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
    }
}

/// The body of a delivery: one event as JSON, the same shape the `nook://events` resource lists.
enum OutgoingWebhookPayload {
    static func object(_ event: NookEvent) -> [String: Any] {
        var object: [String: Any] = ["id": event.id, "sequence": event.sequence, "type": event.kind.rawValue,
                                     "at": ISO8601DateFormatter().string(from: event.at)]
        let optional: [(String, String?)] = [("session_id", event.sessionID), ("title", event.title), ("project", event.project),
                                             ("agent", event.agent), ("detail", event.detail), ("pull_request", event.pullRequest),
                                             ("state", event.state), ("checks", event.checks), ("link", event.link)]
        for (key, value) in optional { if let value, !value.isEmpty { object[key] = value } }
        return object
    }

    static func body(_ event: NookEvent) -> Data {
        (try? JSONSerialization.data(withJSONObject: object(event), options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}

/// The signature of a delivery: HMAC-SHA256 over `<timestamp>.<body>` with the hook's secret, as lowercase hex, sent as
/// `X-Nook-Signature: sha256=<hex>` beside `X-Nook-Timestamp` (Unix seconds). The receiver computes the same and also
/// checks the timestamp is recent (`isFresh`), so an old delivery cannot be replayed.
enum OutgoingWebhookSigning {
    static let signatureHeader = "X-Nook-Signature"
    static let timestampHeader = "X-Nook-Timestamp"
    static let eventHeader = "X-Nook-Event"
    static let deliveryHeader = "X-Nook-Delivery"
    /// How old a delivery may be for a receiver to accept it.
    static let tolerance: TimeInterval = 5 * 60

    static func signature(secret: String, timestamp: Int, body: Data) -> String {
        let message = Data("\(timestamp).".utf8) + body
        return "sha256=" + WebhookHex.encode(PureHMAC.sha256(key: Data(secret.utf8), message: message))
    }

    /// The headers of one delivery attempt.
    static func headers(secret: String, event: NookEvent, delivery: String, body: Data, now: Date) -> [String: String] {
        let timestamp = Int(now.timeIntervalSince1970)
        var headers = ["Content-Type": "application/json", "User-Agent": "Nook-Webhook/1",
                       timestampHeader: String(timestamp), eventHeader: event.kind.rawValue, deliveryHeader: delivery]
        if !secret.isEmpty { headers[signatureHeader] = signature(secret: secret, timestamp: timestamp, body: body) }
        return headers
    }

    /// What a receiver does: the signature matches (compared in constant time) and the timestamp is recent.
    static func verify(secret: String, timestamp: String, body: Data, signature: String, now: Date) -> Bool {
        guard let seconds = Int(timestamp), isFresh(seconds, now: now) else { return false }
        let expected = Data(Self.signature(secret: secret, timestamp: seconds, body: body).utf8)
        return WebhookVerifier.constantTimeEqual(expected, Data(signature.trimmingCharacters(in: .whitespaces).utf8))
    }

    static func isFresh(_ timestamp: Int, now: Date) -> Bool {
        abs(now.timeIntervalSince1970 - TimeInterval(timestamp)) <= tolerance
    }
}

/// When a failed delivery is tried again: after 10 seconds, a minute, 5 minutes and 30 minutes, then it is given up. A
/// network error, a timeout, 408, 429 and every 5xx are worth another try; another 4xx says the request itself is wrong.
enum OutgoingWebhookRetry {
    static let delays: [TimeInterval] = [10, 60, 5 * 60, 30 * 60]
    static var maxAttempts: Int { delays.count + 1 }

    /// `status`: the answer's HTTP status, nil for a network error or a timeout.
    static func isSuccess(_ status: Int?) -> Bool { status.map { (200..<300).contains($0) } ?? false }

    static func isRetryable(_ status: Int?) -> Bool {
        guard let status else { return true }
        return status == 408 || status == 429 || (500..<600).contains(status)
    }

    /// The wait before attempt `attempt + 1` after attempt `attempt` (1-based) failed with `status`; nil: give up. A
    /// `Retry-After` the receiver sent is honoured within the same bounds.
    static func delay(afterAttempt attempt: Int, status: Int?, retryAfter: TimeInterval? = nil) -> TimeInterval? {
        guard !isSuccess(status), isRetryable(status), attempt >= 1, attempt <= delays.count else { return nil }
        let planned = delays[attempt - 1]
        guard let retryAfter, retryAfter > 0 else { return planned }
        return min(max(planned, retryAfter), delays.last ?? planned)
    }
}

/// One try of one delivery, for the hook's log in Settings.
struct OutgoingDeliveryRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var webhookID: String
    var delivery: String
    var kind: NookEventKind
    var at: Date
    var attempt: Int
    /// The HTTP status, nil for a network error.
    var status: Int?
    /// What went wrong, shortened; nil when it arrived.
    var error: String?
    /// When the next try is due; nil when none follows.
    var retryAt: Date?

    var delivered: Bool { OutgoingWebhookRetry.isSuccess(status) }
}

/// The delivery logs of every hook, the newest first, capped per hook.
struct OutgoingDeliveryLog: Codable, Equatable, Sendable {
    static let perHook = 50
    private(set) var records: [OutgoingDeliveryRecord] = []

    mutating func add(_ record: OutgoingDeliveryRecord) {
        records.insert(record, at: 0)
        var kept: [String: Int] = [:]
        records = records.filter { record in
            kept[record.webhookID, default: 0] += 1
            return kept[record.webhookID, default: 0] <= Self.perHook
        }
    }

    mutating func forget(_ webhookID: String) { records.removeAll { $0.webhookID == webhookID } }

    func records(for webhookID: String) -> [OutgoingDeliveryRecord] { records.filter { $0.webhookID == webhookID } }
}
