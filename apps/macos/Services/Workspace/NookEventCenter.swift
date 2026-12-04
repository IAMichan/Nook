import Foundation

/// Where Nook's events for outside agents go (`NookEvents`): kept for the remote MCP's `nook://events` resource, and sent
/// to the outgoing webhooks you set up (Settings › Automation). Setting a hook up is your yes to what it sends; adding,
/// changing and removing one, a test, and the outcome of every delivery go into the audit log. Idle, it does nothing: no
/// timer runs, a retry waits in a task of its own only while one is due.
@MainActor
final class NookEventCenter: ObservableObject {
    static let shared = NookEventCenter()

    @Published private(set) var hooks: [OutgoingWebhook] = []
    @Published private(set) var deliveries = OutgoingDeliveryLog()
    private(set) var log = NookEventLog()
    /// `store.audit` of the app.
    var audit: ((_ tool: String, _ args: String, _ result: String) -> Void)?

    private static let hooksKey = "webhooks.outgoing"
    /// The same event of the same session again this soon is one event (an agent asking three approvals in a row).
    private static let repeatWindow: TimeInterval = 30
    private let logFile: URL
    private var lastPosted: [String: Date] = [:]
    private var retries: [String: Task<Void, Never>] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    init(logFile: URL = NookPaths.supportDirectory.appendingPathComponent("webhook-deliveries.json")) {
        self.logFile = logFile
        if let data = UserDefaults.standard.data(forKey: Self.hooksKey),
           let saved = try? JSONDecoder().decode([OutgoingWebhook].self, from: data) {
            hooks = saved
        }
        if let data = try? Data(contentsOf: logFile), let saved = try? Self.decoder.decode(OutgoingDeliveryLog.self, from: data) {
            deliveries = saved
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: Events

    /// Something happened in a session Nook runs.
    func post(_ kind: NookEventKind, run: WorkspaceRun, detail: String? = nil, pullRequest: String? = nil,
              state: String? = nil, checks: String? = nil) {
        let key = kind.rawValue + "|" + run.id.uuidString + "|" + (pullRequest ?? "") + "|" + (state ?? "") + "|" + (checks ?? "")
        let now = Date()
        if let last = lastPosted[key], now.timeIntervalSince(last) < Self.repeatWindow { return }
        lastPosted[key] = now
        if lastPosted.count > 500 { lastPosted = lastPosted.filter { now.timeIntervalSince($0.value) < Self.repeatWindow } }
        let event = log.append { sequence in
            NookEvent(sequence: sequence, id: UUID().uuidString.lowercased(), kind: kind, at: now, sessionID: run.id.uuidString,
                      title: run.title, project: (run.projectPath as NSString).lastPathComponent, agent: run.provider.displayName,
                      detail: detail, pullRequest: pullRequest, state: state, checks: checks,
                      link: SessionLink.build(id: run.id.uuidString, title: run.title)?.absoluteString)
        }
        for hook in hooks where hook.wants(kind) {
            deliver(event, to: hook, delivery: UUID().uuidString.lowercased(), attempt: 1)
        }
    }

    // MARK: Hooks

    @discardableResult
    func add(name: String, url: String, events: [NookEventKind], secret: String) -> OutgoingWebhook? {
        let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OutgoingWebhook.isValidURL(address), !events.isEmpty else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let hook = OutgoingWebhook(id: UUID().uuidString.lowercased(), name: trimmed.isEmpty ? (URL(string: address)?.host ?? address) : trimmed,
                                   url: address, events: events)
        if !secret.isEmpty { Keychain.write(secret, account: hook.secretAccount) }
        hooks.append(hook)
        save()
        audit?("webhook_add", hook.name + " · " + address, events.map(\.rawValue).joined(separator: ", "))
        return hook
    }

    func update(_ hook: OutgoingWebhook) {
        guard let index = hooks.firstIndex(where: { $0.id == hook.id }), OutgoingWebhook.isValidURL(hook.url) else { return }
        hooks[index] = hook
        save()
        audit?("webhook_change", hook.name + " · " + hook.url,
               (hook.enabled ? "on: " : "off: ") + hook.events.map(\.rawValue).joined(separator: ", "))
    }

    func setSecret(_ secret: String, for id: String) {
        guard let hook = hooks.first(where: { $0.id == id }) else { return }
        Keychain.write(secret, account: hook.secretAccount)
        audit?("webhook_change", hook.name, "secret changed")
    }

    func hasSecret(_ id: String) -> Bool {
        hooks.first { $0.id == id }.flatMap { Keychain.read($0.secretAccount) } != nil
    }

    func remove(_ id: String) {
        guard let hook = hooks.first(where: { $0.id == id }) else { return }
        for (key, task) in retries where key.hasPrefix(id + "|") { task.cancel(); retries[key] = nil }
        Keychain.write("", account: hook.secretAccount)
        hooks.removeAll { $0.id == id }
        deliveries.forget(id)
        save()
        saveLog()
        audit?("webhook_remove", hook.name + " · " + hook.url, "removed")
    }

    /// A test event to one hook, so you see in its log that the address and the secret work.
    func sendTest(_ id: String) {
        guard let hook = hooks.first(where: { $0.id == id }) else { return }
        let now = Date()
        let event = NookEvent(sequence: 0, id: UUID().uuidString.lowercased(), kind: hook.events.first ?? .sessionFinished, at: now,
                              title: "Test from Nook", detail: "A test delivery you sent from Settings.")
        audit?("webhook_test", hook.name + " · " + hook.url, "sent")
        deliver(event, to: hook, delivery: UUID().uuidString.lowercased(), attempt: 1)
    }

    // MARK: Delivery

    private func deliver(_ event: NookEvent, to hook: OutgoingWebhook, delivery: String, attempt: Int) {
        guard let url = URL(string: hook.url) else { return }
        let body = OutgoingWebhookPayload.body(event)
        let secret = Keychain.read(hook.secretAccount) ?? ""
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in OutgoingWebhookSigning.headers(secret: secret, event: event, delivery: delivery, body: body, now: Date()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let key = hook.id + "|" + delivery
        let session = self.session
        retries[key] = Task { [weak self] in
            var status: Int?
            var failure: String?
            var retryAfter: TimeInterval?
            do {
                let (_, response) = try await session.data(for: request)
                let http = response as? HTTPURLResponse
                status = http?.statusCode
                retryAfter = (http?.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init)
                if !OutgoingWebhookRetry.isSuccess(status) { failure = "HTTP \(status ?? 0)" }
            } catch {
                failure = String(error.localizedDescription.prefix(160))
            }
            guard let self, !Task.isCancelled else { return }
            let wait = OutgoingWebhookRetry.delay(afterAttempt: attempt, status: status, retryAfter: retryAfter)
            let now = Date()
            self.deliveries.add(OutgoingDeliveryRecord(id: UUID().uuidString.lowercased(), webhookID: hook.id, delivery: delivery,
                                                      kind: event.kind, at: now, attempt: attempt, status: status, error: failure,
                                                      retryAt: wait.map { now.addingTimeInterval($0) }))
            self.saveLog()
            guard let wait else {
                self.retries[key] = nil
                if event.sequence > 0 {
                    self.audit?("webhook_delivery", hook.name + " · " + event.kind.rawValue,
                                failure.map { "failed after \(attempt) attempt(s): " + $0 } ?? "delivered")
                }
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let current = self.hooks.first(where: { $0.id == hook.id }), current.enabled else {
                self.retries[key] = nil
                return
            }
            self.deliver(event, to: current, delivery: delivery, attempt: attempt + 1)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hooks) { UserDefaults.standard.set(data, forKey: Self.hooksKey) }
    }

    private func saveLog() {
        guard let data = try? Self.encoder.encode(deliveries) else { return }
        try? SafeStorage.write(data, to: logFile)
    }
}
