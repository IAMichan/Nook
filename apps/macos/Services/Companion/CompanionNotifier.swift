import Foundation
import CoreGraphics
import Combine

/// Turns what happens in the workspace (an approval, a question, a finished or failed turn) into pushes to the paired
/// phones, within the user's rules (`PushSettings`): which events, only when away, quiet hours, titles or not. It also
/// keeps each phone's Live Activities current (one per working session, `LiveActivityPlanner`).
@MainActor
final class CompanionNotifier: ObservableObject {
    static let shared = CompanionNotifier()

    @Published private(set) var lastResult: String?
    private weak var app: AppModel?
    private var ledger = PushLedger()
    /// One planner per paired phone: what its Live Activities were last told.
    private var live: [String: LiveActivityPlanner] = [:]
    private var liveWatch: AnyCancellable?
    private var liveTimer: Timer?
    private var storeWatch: AnyCancellable?

    func attach(app: AppModel) {
        self.app = app
        let store = CompanionStore.shared
        storeWatch = store.$enabled
            .combineLatest(store.$push, store.$devices)
            .map { enabled, push, devices in
                enabled && push.enabled && devices.contains(where: \.wantsLiveActivities)
            }
            .removeDuplicates()
            // `@Published` fires before the new value is stored; wait a run-loop turn so `refreshLiveActivities` reads it.
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncLiveMonitoring()
            }
    }

    private func syncLiveMonitoring() {
        let store = CompanionStore.shared
        let active = store.enabled && store.push.enabled && store.devices.contains(where: \.wantsLiveActivities)
        guard active, let app else {
            liveWatch = nil
            liveTimer?.invalidate()
            liveTimer = nil
            if !live.isEmpty { refreshLiveActivities() }
            return
        }
        if liveWatch == nil {
            // A session that starts, waits or finishes changes the workspace or the hub. Streaming text changes them many
            // times a second, so at most one look every three seconds; the planner sends only what changed.
            liveWatch = app.workspace.objectWillChange.merge(with: app.workspace.timelines.objectWillChange, app.hub.changes)
                .throttle(for: .seconds(3), scheduler: RunLoop.main, latest: true)
                // `objectWillChange` fires before the change lands; look on a later turn of the run loop.
                .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshLiveActivities() } }
        }
        if liveTimer == nil {
            // Heartbeats (which move the stale date on) and phase changes held back by the rate limit.
            liveTimer = Timer.scheduledCoalesced(withTimeInterval: 15) { [weak self] _ in
                Task { @MainActor in
                    let store = CompanionStore.shared
                    guard store.enabled, Self.canSendLiveActivities, store.push.enabled,
                          store.devices.contains(where: \.wantsLiveActivities) else { return }
                    self?.refreshLiveActivities()
                }
            }
        }
        refreshLiveActivities()
    }

    /// Idle for two minutes, or the screen is locked (`AttentionContext.awayFromMac`).
    static func userIsAway() -> Bool {
        AttentionSignals.current().awayFromMac
    }

    // MARK: Live Activities

    /// Brings every phone's Live Activities in line with the sessions as they are now: start, update, end. Cheap when
    /// nothing changed; nothing at all when no phone has Live Activities or push is not set up.
    func refreshLiveActivities(now: Date = Date()) {
        let store = CompanionStore.shared
        let targets = store.devices.filter(\.wantsLiveActivities)
        live = live.filter { id, _ in targets.contains { $0.id == id } }
        guard let app, store.enabled, Self.canSendLiveActivities, store.push.enabled, !targets.isEmpty else { return }
        let snapshots = CompanionServer.shared.digests(app).map { LiveActivitySnapshot(digest: $0, includeTitle: store.push.includeTitle) }
        for device in targets {
            var planner = live[device.id] ?? LiveActivityPlanner()
            let actions = planner.plan(snapshots, canStart: device.liveStartToken != nil,
                                       tokens: Set((device.liveTokens ?? [:]).keys), now: now)
            live[device.id] = planner
            for action in actions { deliverLive(action, to: device) }
        }
    }

    private func deliverLive(_ action: LiveActivityAction, to device: PairedDevice) {
        let token = action.event == .start ? device.liveStartToken : device.liveTokens?[action.session]
        guard let token else { return }
        // A push-to-start needs an alert; it has no sound and says only who started working.
        var alert: (title: String, body: String)?
        if action.event == .start, let attributes = action.attributes {
            alert = (attributes.title.isEmpty ? attributes.agent : "\(attributes.agent) · \(attributes.title)", tr("live.started"))
        }
        let production = device.liveProduction ?? device.pushProduction ?? true
        let useRelay = RelayPushClient.shared.active
        Task {
            let result: APNsClient.Result
            if useRelay {
                result = await RelayPushClient.shared.sendLiveActivity(action, to: device, token: token,
                                                                       production: production, alert: alert)
            } else {
                let payload = LiveActivityPayload.make(action, now: Date(), alert: alert)
                result = await APNsClient.shared.send(payload: payload, to: token, production: production, collapseID: nil,
                                                      priority: action.urgent ? 10 : 5, liveActivity: true)
            }
            let store = CompanionStore.shared
            switch (result.outcome, action.event) {
            case (.delivered, .end):
                store.applyLive(device: device.id, LiveActivityRegistration(kind: .ended, session: action.session))
            case (.delivered, _):
                break
            case (.dropToken, .start):
                // The phone sends a new one when iOS gives it one.
                store.dropLiveStartToken(device: device.id)
                live[device.id]?.forget(action.session, now: Date())
            case (.dropToken, _):
                store.applyLive(device: device.id, LiveActivityRegistration(kind: .ended, session: action.session))
                live[device.id]?.forget(action.session, now: Date())
            case (_, .start):
                // Not started: try again after the cooldown rather than updating an activity that is not there.
                live[device.id]?.forget(action.session, now: Date())
            default:
                break
            }
            if action.event != .update || result.outcome != .delivered {
                app?.store.audit(tool: "companion_live", args: "\(action.event.rawValue) · \(device.name)",
                                 result: result.outcome == .delivered ? "ok" : (result.reason ?? "\(result.status)"))
            }
        }
    }

    func approval(_ run: WorkspaceRun, _ pending: PendingPermission) {
        var safe: Bool?
        if let command = (pending.input.object as? [String: Any])?["command"] as? String { safe = CommandRisk.assess(command).level == .safe }
        notify(PushEvent(kind: .approval, session: run.id.uuidString, item: pending.id, agent: run.provider.displayName, title: run.title,
                         canAllow: CompanionPolicy.canAllow(tool: pending.tool, commandIsSafe: safe)))
    }

    func question(_ run: WorkspaceRun, _ pending: PendingQuestion) {
        notify(PushEvent(kind: .question, session: run.id.uuidString, item: pending.id, agent: run.provider.displayName, title: run.title,
                         canAllow: pending.questions.count == 1))
    }

    func turnFinished(_ run: WorkspaceRun) {
        let kind: PushEvent.Kind = run.status == .failed ? (run.limitedAt != nil ? .limited : .failed) : .finished
        // A session you snoozed or marked finished says nothing until it needs you, on the phone as on the Mac.
        let snoozed = (run.snoozedUntil ?? .distantPast) > Date()
        let settled = FinishedSessions.shared.contains(FinishedSessions.key(run: run))
        notify(PushEvent(kind: kind, session: run.id.uuidString, item: nil, agent: run.provider.displayName, title: run.title),
               turn: Int(run.updatedAt.timeIntervalSince1970), snoozed: snoozed, settled: settled)
    }

    /// A permission request from an agent running in a terminal, or through the workspace bridge (`CompanionAgents`).
    func approval(_ approval: AgentApproval) {
        guard let hub = app?.hub, let session = CompanionAgents.sessionID(approval, hub: hub) else { return }
        notify(PushEvent(kind: .approval, session: session, item: approval.id, agent: approval.agentName, title: approval.project,
                         canAllow: CompanionAgents.canAllow(approval)))
    }

    /// A terminal agent asks a question: the phone is told, the answer is given on the Mac.
    func question(_ request: AgentQuestionRequest) {
        notify(PushEvent(kind: .question, session: CompanionAgents.terminalPrefix + request.sessionKey, item: request.id,
                         agent: request.agentName, title: request.project))
    }

    /// A terminal agent finished or failed. Waiting on you is told by its approval or question.
    func attention(_ session: AgentSession) {
        let kind: PushEvent.Kind
        switch session.status {
        case .done: kind = .finished
        case .failed: kind = .failed
        default: return
        }
        let settled = FinishedSessions.shared.contains(FinishedSessions.key(session: session))
        notify(PushEvent(kind: kind, session: CompanionAgents.terminalPrefix + session.id, item: nil, agent: session.name,
                         title: session.project), turn: Int((session.updated ?? Date()).timeIntervalSince1970), settled: settled)
    }

    /// Notifications can go out: with the user's own APNs key, or sealed through the relay (`RelayPushClient`).
    static var canSendAlerts: Bool { CompanionStore.shared.canPush || RelayPushClient.shared.active }
    /// Live Activities can go out: with the user's own APNs key, or through the relay (`CompanionFeature.liveRelayActivity`).
    static var canSendLiveActivities: Bool { CompanionStore.shared.canPush || RelayPushClient.shared.active }

    /// Sends a push within the phone's rules (`PushPolicy`) and the Mac's: the agent's app switched on in Settings ›
    /// Notifications, the session neither snoozed nor settled (`NoticeRules.allowsAgentPush`; what waits on you always
    /// goes), and the quiet hours the Mac keeps (`NoticeRules.quietHours`).
    private func notify(_ event: PushEvent, turn: Int = 0, snoozed: Bool = false, settled: Bool = false) {
        let store = CompanionStore.shared
        guard store.enabled, Self.canSendAlerts else { return }
        let rules = AppSettings.shared.noticeRules
        guard rules.allowsAgentPush(event.kind, app: event.agent, snoozed: snoozed, settled: settled) else { return }
        // A phone connected live with the app in front already shows it (`ForegroundPolicy`).
        let targets = store.devices.filter { $0.pushToken != nil && !CompanionServer.shared.phoneInFront($0.id) }
        guard !targets.isEmpty else { return }
        guard PushPolicy.skipReason(event, settings: store.push, away: Self.userIsAway(), now: Date(),
                                    quietHours: .some(rules.quietHours)) == nil else { return }
        guard ledger.admit(event, turn: turn) else { return }
        deliver(event, turn: turn, to: targets, test: false)
    }

    /// A test push to every paired phone, ignoring the rules, so the key and the setup can be checked.
    func sendTest() {
        let event = PushEvent(kind: .finished, session: "test", item: nil, agent: "Nook", title: "")
        deliver(event, turn: Int(Date().timeIntervalSince1970), to: CompanionStore.shared.devices.filter { $0.pushToken != nil }, test: true)
    }

    private func badge() -> Int {
        guard let app else { return 0 }
        let workspace = app.workspace
        let runs = workspace.runs.count(where: { !(workspace.approvals[$0.id] ?? []).isEmpty || !(workspace.questions[$0.id] ?? []).isEmpty })
        // Terminal sessions and bridge requests that wait on you.
        let others = Set(app.approvals.pending.compactMap { CompanionAgents.sessionID($0, hub: app.hub) })
        return runs + others.count
    }

    private func text(_ event: PushEvent, test: Bool) -> (title: String, body: String) {
        if test { return ("Nook", tr("push.test")) }
        let store = CompanionStore.shared
        let title = store.push.includeTitle && !event.title.isEmpty ? "\(event.agent) · \(event.title)" : event.agent
        switch event.kind {
        case .approval: return (title, tr("push.approval"))
        case .question: return (title, tr("push.question"))
        case .failed: return (title, tr("push.failed"))
        case .limited:
            let run = UUID(uuidString: event.session).flatMap { app?.workspace.run($0) }
            let next = run.flatMap { app?.workspace.limitNextStep($0) }
            return (title, [tr("push.limited"), next].compactMap { $0 }.joined(separator: " "))
        case .finished: return (title, tr("push.finished"))
        }
    }

    private func deliver(_ event: PushEvent, turn: Int, to devices: [PairedDevice], test: Bool) {
        let words = text(event, test: test)
        let count = badge()
        let collapse = APNsPayload.collapseID(event, turn: turn)
        // Through the relay the text is sealed for each phone; Apple and the relay see only "Nook needs you".
        let relay = RelayPushClient.shared.active ? RelayPushClient.shared : nil
        Task {
            var summary: [String] = []
            for device in devices {
                guard let token = device.pushToken else { continue }
                var deviceEvent = event
                if deviceEvent.kind == .approval, !deviceEvent.canAllow,
                   device.grantedScopes.contains(.approve), device.grantedScopes.contains(.fullControl) {
                    deviceEvent.canAllow = true
                }
                // Each phone is told which of its pairings this is (`mac`), so its buttons reach this Mac from anywhere.
                let result: APNsClient.Result
                // An Android phone (Firebase) is reached only through the relay, whatever the route for iPhones is.
                let android = device.pushService == FCMToken.service
                if android, !RelayPushClient.shared.reachable {
                    summary.append("\(device.name): \(tr("push.androidNeedsRelay"))")
                    continue
                }
                if let relay = android ? RelayPushClient.shared : relay {
                    let sealed = RelayPushContent(title: words.title, body: words.body, category: PushPolicy.category(deviceEvent),
                                                  thread: deviceEvent.session, session: deviceEvent.session, item: deviceEvent.item,
                                                  badge: count, mac: device.id)
                    result = await relay.send(sealed, to: device, collapseKey: collapse, urgent: PushPolicy.isUrgent(deviceEvent.kind))
                } else {
                    let payload = APNsPayload.make(deviceEvent, title: words.title, body: words.body, badge: count, mac: device.id)
                    result = await APNsClient.shared.send(payload: payload, to: token, production: device.pushProduction ?? true,
                                                          collapseID: collapse)
                }
                switch result.outcome {
                case .delivered: summary.append("\(device.name): ok")
                case .dropToken:
                    CompanionStore.shared.setPush(device: device.id, token: nil, production: nil)
                    summary.append("\(device.name): \(tr("push.tokenDropped"))")
                case .retryLater: summary.append("\(device.name): \(tr("push.retryLater"))")
                case .configuration: summary.append("\(device.name): \(result.reason ?? "\(result.status)")")
                }
            }
            lastResult = summary.joined(separator: " · ")
            app?.store.audit(tool: test ? "companion_push_test" : "companion_push", args: "\(event.kind.rawValue) · \(devices.count)", result: lastResult ?? "")
        }
    }
}
