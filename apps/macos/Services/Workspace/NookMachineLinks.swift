import Foundation
import Network
import AppKit

// A live connection to every computer paired with a machine code (`NookMachines`), as t3code keeps one to every paired
// environment and the iPhone companion keeps one to its Mac (docs/WORKSPACE-AGENTS.md, "Staying connected to a Nook
// computer"). One supervisor per machine owns its connection and its retries:
//
// - it races every route at once (`RouteProbe.connect`, LAN before tailnet before relay) and subscribes on the winner,
//   so the computer pushes its sessions whenever they change, with a ping while idle to catch a socket that died silently;
// - a break starts a grace (`ConnectionGrace`): reconnecting quickly and saying nothing for a few seconds, because the
//   relay moving a socket or Wi-Fi switching is back before anyone notices; only then the machine shows as offline;
// - after that it backs off with jitter (`RetryBackoff`), and a wake from sleep or a network change wakes it at once
//   with the backoff reset; while connected over a later route it checks now and then whether an earlier one answers;
// - offline, it checks every route once more in detail (`RouteDiagnostics`, `CompanionDiagnosis`) and says why: the
//   computer is not on this network, Nook there is closed or not on its relay, something else answers there.
//
// The connection carries no SSH. It is what makes the machine's state known before you use it, and how the Mac follows
// and drives the sessions that run in Nook there, as t3code's clients drive its server: their rows in the Agents list
// (`NookRemoteSessions`), the open one's conversation (`watch`), and what you send, allow, answer or stop.

/// The conversations followed on other computers, by list id (`NookRemoteSessionID`). Apart from `NookMachineLinks`,
/// so a streaming answer redraws only the open session's page, never the list.
@MainActor
final class NookRemoteTimelines: ObservableObject {
    static let shared = NookRemoteTimelines()
    @Published private(set) var entries: [String: [TimelineEntry]] = [:]

    func set(_ id: String, _ timeline: [TimelineEntry]) {
        if entries[id] != timeline { entries[id] = timeline }
    }

    func forget(machine: String) {
        entries = entries.filter { NookRemoteSessionID.parse($0.key)?.machine != machine }
    }
}

@MainActor
final class NookMachineLinks: ObservableObject {
    static let shared = NookMachineLinks()

    @Published private(set) var states: [String: NookMachineLinkState] = [:]
    private var links: [String: NookMachineLink] = [:]
    private var pathMonitor: NWPathMonitor?
    private var pathSignature: String?
    /// This Mac has a network (`NWPathMonitor`); true until the monitor says otherwise.
    private(set) var isOnline = true
    private var observers: [NSObjectProtocol] = []

    /// At launch: a supervisor per machine, and the wakeups that make them look again at once.
    func start() {
        ClockOffsets.log = .mac
        sync()
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in NookMachineLinks.shared.wakeAll(reason: "wake") }
        })
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let signature = path.status == .satisfied
                ? path.availableInterfaces.map { "\($0.name)" }.joined(separator: ",") + (path.isExpensive ? "!" : "")
                : nil
            Task { @MainActor in NookMachineLinks.shared.networkChanged(signature) }
        }
        monitor.start(queue: DispatchQueue(label: "nl.imdigital.nook.machines.path"))
        pathMonitor = monitor
    }

    /// Machines added or removed: a supervisor for every machine there is, none for one that went.
    func sync() {
        let machines = NookMachines.load()
        let ids = Set(machines.map(\.id))
        for (id, link) in links where !ids.contains(id) {
            link.stop()
            links[id] = nil
            states[id] = nil
            NookRemoteTimelines.shared.forget(machine: id)
        }
        for machine in machines where links[machine.id] == nil {
            let link = NookMachineLink(machineID: machine.id) { [weak self] state in
                self?.states[machine.id] = state
            } publishTimeline: { session, entries in
                NookRemoteTimelines.shared.set(NookRemoteSessionID.make(machine: machine.id, session: session), entries)
            }
            links[machine.id] = link
            states[machine.id] = NookMachineLinkState()
            link.start()
        }
    }

    /// The open session's conversation follows live (`watch`): one per machine, as on the phone.
    func watch(_ machine: String, session: String) {
        links[machine]?.watch(session)
    }

    /// The open session closed: that computer stops sending its conversation.
    func unwatch(_ machine: String, session: String) {
        links[machine]?.unwatch(session)
    }

    /// Sends a message to a session there (it is queued there while a turn runs).
    func send(_ machine: String, session: String, text: String) async -> CompanionResponse? {
        await request(machine, CompanionRequest(op: .send, session: session, text: text))
    }

    /// Allows or denies what a session there asks; `always` allows it for the rest of the session.
    func decide(_ machine: String, session: String, item: String, allow: Bool, always: Bool = false) async -> CompanionResponse? {
        var request = CompanionRequest(op: .decide, session: session, item: item, allow: allow)
        if allow, always { request.decision = "always" }
        return await self.request(machine, request)
    }

    /// Answers a question a session there asks: per question the options picked (or your own words).
    func answer(_ machine: String, session: String, item: String, answers: [String: [String]]) async -> CompanionResponse? {
        var request = CompanionRequest(op: .answer, session: session, item: item)
        request.answers = answers
        return await self.request(machine, request)
    }

    /// What a new session there can start with: its agents and the folders it works in.
    func launchOptions(_ machine: String) async -> LaunchOptions? {
        await request(machine, CompanionRequest(op: .options))?.launch
    }

    /// Starts a session there; the answer's `created` is its id there.
    func start(_ machine: String, launch: LaunchRequest) async -> CompanionResponse? {
        await request(machine, CompanionRequest(op: .start, launch: launch), timeout: 60)
    }

    /// Stops the turn a session there runs.
    func stop(_ machine: String, session: String, turn: String?) async -> CompanionResponse? {
        var request = CompanionRequest(op: .stop, session: session)
        request.turn = turn
        return await self.request(machine, request)
    }

    /// The state of the machine with this pairing id (`RemoteMachine.nookMachine`).
    func state(_ pairingID: String?) -> NookMachineLinkState? {
        pairingID.flatMap { states[$0] }
    }

    /// "Try again" from Settings: an attempt now, with the backoff reset.
    func reconnect(_ pairingID: String) {
        links[pairingID]?.wake(reason: "user")
    }

    /// A request to that computer over its live connection; nil when it is not connected or did not answer.
    func request(_ pairingID: String, _ request: CompanionRequest, timeout: TimeInterval = 20) async -> CompanionResponse? {
        await links[pairingID]?.request(request, timeout: timeout)
    }

    private func wakeAll(reason: String) {
        for link in links.values { link.wake(reason: reason) }
    }

    private func networkChanged(_ signature: String?) {
        let previous = pathSignature
        pathSignature = signature
        isOnline = signature != nil
        guard signature != nil, previous != signature else { return }
        // The first report at launch is no change.
        if previous == nil, links.values.allSatisfy({ $0.hasNeverFailed }) { return }
        wakeAll(reason: "network")
    }
}

/// One machine's supervisor: the only owner of its connection and retries.
@MainActor
final class NookMachineLink {
    let machineID: String
    private let publish: (NookMachineLinkState) -> Void
    private let publishTimeline: (String, [TimelineEntry]) -> Void
    /// The session whose conversation follows live (`watch`), again after every reconnect.
    private var watched: String?
    /// The conversations as they last came, to apply what changed since.
    private var timelines: [String: [TimelineEntry]] = [:]
    private var state = NookMachineLinkState() { didSet { if state != oldValue { publish(state) } } }

    private var supervisor: Task<Void, Never>?
    private var channel: CompanionChannel?
    private var failures = 0
    private var grace = ConnectionGrace()
    private var pauseSleep: Task<Void, Never>?
    /// Set when a channel was closed on purpose (a better route answered, a probe failed): connect again at once.
    private var replacing = false
    private var preferredRoute: CompanionRoute?
    private var silentRoutes = SilentRouteBackoff()
    private var cooldowns = RouteCooldowns()
    private var lastDiagnosed: Date?

    var hasNeverFailed: Bool { failures == 0 }

    init(machineID: String, publish: @escaping (NookMachineLinkState) -> Void,
         publishTimeline: @escaping (String, [TimelineEntry]) -> Void) {
        self.machineID = machineID
        self.publish = publish
        self.publishTimeline = publishTimeline
    }

    func watch(_ session: String) {
        watched = session
        guard let channel, channel.isOpen else { return }
        Task { await follow(session, on: channel) }
    }

    func unwatch(_ session: String) {
        guard watched == session else { return }
        watched = nil
        guard let channel, channel.isOpen else { return }
        Task { _ = try? await channel.request(CompanionRequest(op: .watch), timeout: 20) }
    }

    /// The recent conversation once, then only what changes (`watch` from the last entry known here).
    private func follow(_ session: String, on channel: CompanionChannel) async {
        if timelines[session] == nil,
           let page = try? await channel.request(CompanionRequest(op: .timeline, session: session), timeout: 20),
           page.ok, let entries = page.timeline {
            setTimeline(session, entries)
        }
        guard watched == session else { return }
        let answer = try? await channel.request(CompanionRequest(op: .watch, session: session, item: timelines[session]?.last?.id),
                                                timeout: 20)
        if let answer, answer.ok, answer.timelineSession == nil, answer.timeline != nil {
            var update = answer
            update.timelineSession = session
            take(update)
        }
    }

    private func setTimeline(_ session: String, _ entries: [TimelineEntry]) {
        timelines[session] = entries
        publishTimeline(session, entries)
    }

    func start() {
        guard supervisor == nil else { return }
        supervisor = Task { [weak self] in await self?.supervise() }
    }

    func stop() {
        supervisor?.cancel()
        supervisor = nil
        pauseSleep?.cancel()
        channel?.close()
        channel = nil
    }

    /// Back from sleep, another network, or "Try again": a live channel is probed (and replaced when silent), a wait
    /// between attempts ends now with the backoff reset.
    func wake(reason: String) {
        CompanionDiagnosticsLog.mac.record("machineWake", ["reason": reason])
        silentRoutes.reset()
        failures = 0
        if let channel {
            Task { await probe(channel) }
        } else {
            pauseSleep?.cancel()
        }
    }

    func request(_ request: CompanionRequest, timeout: TimeInterval) async -> CompanionResponse? {
        guard let channel, channel.isOpen else { return nil }
        return try? await channel.request(request, timeout: timeout)
    }

    // MARK: Supervising

    private func supervise() async {
        while !Task.isCancelled {
            guard let machine = NookMachines.load().first(where: { $0.id == machineID }) else { return }
            guard let key = MachineTunnels.shared.key(machineID) else {
                // The pairing key is gone from the Keychain: nothing to try until the machine is added again.
                state.phase = .offline
                state.diagnosis = CompanionDiagnosis.Result(cause: .notPaired, hops: [], steps: [.pairAgain], fastestMilliseconds: nil)
                return
            }
            let routes = attemptOrder(MachineTunnels.shared.routes(machine))
            let deviceID = PairedDevice.identifier(forKey: key)
            // The channel may learn the computer's time while it connects (`CompanionChannel.handle`), before the answer
            // comes back here: compare with the offset from before, as the iPhone's supervisor does.
            let clockBefore = ClockOffsets.offset(for: deviceID)
            let connected = await RouteProbe.connect(routes, key: key, makeSubscribe: Self.subscribeRequest)
            if Task.isCancelled { connected?.channel.close(); return }

            guard let connected else {
                CompanionDiagnosticsLog.mac.record("machineUnreachable", ["routes": routes.map(\.logKind).joined(separator: ","),
                                                                          "failures": String(failures)])
                failures += 1
                await unreachable(routes: routes, key: key, lastError: nil)
                await pause(grace.retryWait(RetryBackoff.delay(failures: failures, random: .random(in: 0...1)), at: Date()))
                continue
            }
            if let preferred = preferredRoute, preferred.hostKey != connected.channel.route.hostKey { cooldowns.hold(preferred, now: Date()) }
            preferredRoute = nil
            guard connected.answer.ok else {
                connected.channel.close()
                // The computer said its time: the next attempt carries the corrected time, at once.
                if connected.answer.error == .stale,
                   ClockOffsets.learn(from: connected.answer, mac: deviceID)
                    || CompanionClock.changed(clockBefore, ClockOffsets.offset(for: deviceID)) { continue }
                failures = connected.answer.error == .stale ? max(failures + 1, 6) : failures + 1
                await unreachable(routes: routes, key: key, lastError: connected.answer.error)
                await pause(RetryBackoff.delay(failures: failures, random: .random(in: 0...1)))
                continue
            }

            let up = await run(connected)
            if Task.isCancelled { return }
            if replacing {
                replacing = false
                continue
            }
            // A connection that stayed up was closed by the other side's host now and then (the relay moved it):
            // back in a moment. One that broke quickly backs off.
            if up >= RetryBackoff.stableAfter {
                failures = 0
                await pause(RetryBackoff.afterStable(random: .random(in: 0...1)))
            } else {
                failures += 1
                await pause(grace.retryWait(RetryBackoff.delay(failures: failures, random: .random(in: 0...1)), at: Date()))
            }
        }
    }

    /// Runs a subscribed channel until it closes; how long it stayed up.
    private func run(_ connected: RouteProbe.Connected) async -> TimeInterval {
        let channel = connected.channel
        let route = channel.route
        let since = Date()
        self.channel = channel
        MachineTunnels.shared.remember(route, for: machineID)
        grace.end()
        take(connected.answer)
        state.phase = .connected(route)
        state.diagnosis = nil
        state.lastConnected = since
        state.nextAttempt = nil
        channel.attachUpdateHandler { [weak self] update in
            Task { @MainActor in self?.take(update) }
        }
        channel.startHeartbeat()
        if let watched { Task { await follow(watched, on: channel) } }
        CompanionDiagnosticsLog.mac.record("machineConnected", ["route": route.logKind])
        Log.agents.notice("Nook machine \(self.machineID, privacy: .public): connected over \(route.logKind, privacy: .public)")

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await channel.waitClosed() }
            group.addTask { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(CompanionTiming.betterRouteEvery))
                    if Task.isCancelled { return }
                    await self?.checkBetterRoutes(channel)
                }
            }
            await group.next()
            group.cancelAll()
        }
        if self.channel === channel { self.channel = nil }
        let up = Date().timeIntervalSince(since)
        CompanionDiagnosticsLog.mac.record("machineClosed", ["route": route.logKind, "up": String(Int(up)),
                                                             "replacing": replacing ? "yes" : "no"])
        // Stopped (removed, or revoked by that computer, which set its own state): nothing reconnects.
        if !replacing, !Task.isCancelled, supervisor != nil {
            grace.lost(at: Date())
            state.phase = .reconnecting
        }
        return up
    }

    /// What the computer sent: its sessions, in full or as a change to the list it sent before.
    private func take(_ response: CompanionResponse) {
        if response.revoked == true {
            // The computer removed this Mac: nothing opens any more until it is added again.
            stop()
            state.phase = .offline
            state.diagnosis = CompanionDiagnosis.Result(cause: .notPaired, hops: [], steps: [.pairAgain], fastestMilliseconds: nil)
            return
        }
        if let session = response.timelineSession, response.timeline != nil || response.timelineAppend != nil {
            let old = timelines[session]
            let next = response.timelineAppend.flatMap { TimelineDelta.applyAppend($0, to: old) }
                ?? response.timeline.flatMap { TimelineDelta.apply($0, after: response.timelineAfter, to: old) }
            if let next {
                setTimeline(session, next)
            } else if session == watched, let channel {
                // The change built on an entry this Mac lacks: follow again from the start.
                timelines[session] = nil
                Task { await follow(session, on: channel) }
            }
        }
        if let full = response.sessions {
            state.sessions = full
        } else if response.sessionsChanged != nil || response.sessionsRemoved != nil || response.sessionsOrder != nil {
            if let merged = SessionListDelta.apply(changed: response.sessionsChanged ?? [], removed: response.sessionsRemoved ?? [],
                                                   order: response.sessionsOrder, to: state.sessions) {
                state.sessions = merged
            } else if let channel {
                // The change did not fit the list here: ask for all of it.
                Task {
                    if let answer = try? await channel.request(CompanionRequest.versioned(.list), timeout: 20) { take(answer) }
                }
            }
        }
    }

    /// Nothing answered (or it refused): within a grace keep quiet and try again soon, otherwise say it is offline, and
    /// why, after one detailed check of every route (at most once a minute).
    private func unreachable(routes: [CompanionRoute], key: Data, lastError: CompanionError?) async {
        let now = Date()
        if let left = grace.remaining(at: now), left > 0 {
            state.phase = .reconnecting
            return
        }
        grace.end()
        state.phase = .offline
        if lastDiagnosed.map({ now.timeIntervalSince($0) >= 60 }) ?? true || lastError != nil {
            lastDiagnosed = now
            state.diagnosis = await Self.diagnose(routes: routes, key: key, lastError: lastError,
                                                  online: NookMachineLinks.shared.isOnline)
        }
        state.nextAttempt = now.addingTimeInterval(RetryBackoff.delay(failures: failures, random: 0.5))
    }

    /// `online`: whether this Mac has a network at all; without one every route fails and the cause is here.
    nonisolated static func diagnose(routes: [CompanionRoute], key: Data, lastError: CompanionError?,
                                     online: Bool = true) async -> CompanionDiagnosis.Result {
        let probes = await withTaskGroup(of: CompanionDiagnosis.Probe.self) { group in
            for route in routes {
                group.addTask { .init(route: route, outcome: await RouteDiagnostics.probe(route, key: key, timeout: route.isRelay ? 8 : 4)) }
            }
            var all: [CompanionDiagnosis.Probe] = []
            for await probe in group { all.append(probe) }
            return routes.compactMap { route in all.first { $0.route == route } }
        }
        let closeCode = probes.compactMap { probe -> Int? in
            if case .closed(let code) = probe.outcome { return code }
            return nil
        }.first
        return CompanionDiagnosis.diagnose(.init(online: online, probes: probes, lastError: lastError, lastCloseCode: closeCode))
    }

    // MARK: Routes

    /// A better route that just answered first, routes on cooldown last.
    private func attemptOrder(_ routes: [CompanionRoute]) -> [CompanionRoute] {
        let now = Date()
        var ordered = routes.filter { cooldowns.allows($0, now: now) } + routes.filter { !cooldowns.allows($0, now: now) }
        if let preferred = preferredRoute, let index = ordered.firstIndex(where: { $0.hostKey == preferred.hostKey }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    /// Connected over a later route (the relay, while at home): when an earlier one answers now, connect over it.
    private func checkBetterRoutes(_ channel: CompanionChannel) async {
        guard self.channel === channel, let machine = NookMachines.load().first(where: { $0.id == machineID }),
              let key = MachineTunnels.shared.key(machineID) else { return }
        let routes = NookMachines.routes(machine)
        guard let index = routes.firstIndex(where: { $0.hostKey == channel.route.hostKey }), index > 0 else { return }
        let now = Date()
        for route in routes[..<index] where silentRoutes.allows(route, now: now) && cooldowns.allows(route, now: now) {
            let answer = await RouteProbe.check(route, key: key, request: CompanionRequest(op: .ping),
                                                timeout: CompanionTiming.routeCheckTimeout)
            guard self.channel === channel else { return }
            guard answer?.ok == true else {
                silentRoutes.recordSilent(route, now: Date())
                continue
            }
            silentRoutes.recordAnswered(route)
            CompanionDiagnosticsLog.mac.record("machineBetterRoute", ["from": channel.route.logKind, "to": route.logKind])
            preferredRoute = route
            replacing = true
            channel.close()
            return
        }
    }

    /// A quick look whether the channel still answers; if not it is replaced at once.
    private func probe(_ channel: CompanionChannel) async {
        do {
            _ = try await channel.request(CompanionRequest(op: .ping), timeout: CompanionTiming.probeTimeout(for: channel.route))
        } catch {
            guard self.channel === channel else { return }
            CompanionDiagnosticsLog.mac.record("machineProbeFailed", ["route": channel.route.logKind])
            replacing = true
            channel.close()
        }
    }

    // MARK: Waiting

    /// One sleep for the whole wait, which `wake` (or stopping) ends early.
    private func pause(_ seconds: TimeInterval) async {
        if case .offline = state.phase { state.nextAttempt = Date().addingTimeInterval(seconds) }
        let sleep = Task<Void, Never> { try? await Task.sleep(for: .seconds(max(0, seconds))) }
        pauseSleep = sleep
        await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
        if pauseSleep == sleep { pauseSleep = nil }
    }

    private static func subscribeRequest() -> CompanionRequest {
        var request = CompanionRequest.versioned(.subscribe)
        request.foreground = true
        request.deltas = true
        return request
    }
}
