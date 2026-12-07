import Combine
import Foundation
import Network

/// The Mac side of the iPhone companion: a TCP listener (announced on the local network with Bonjour) that answers sealed
/// requests from paired phones. Nothing is readable without a pairing key, nothing is accepted that is stale, repeated or
/// too frequent, and what a phone may do is limited by `CompanionPolicy`. Every action lands in the audit log.
///
/// A phone that subscribes keeps its connection open: the Mac sends the sessions again whenever they change, and the
/// phone pings it to tell a live connection from a dead one (docs/COMPANION.md, "Staying connected"). A request that
/// changed something is answered once; a repeat of its id gets the same answer (`CommandReceipts`).
@MainActor
final class CompanionServer: ObservableObject {
    static let shared = CompanionServer()

    enum State: Equatable {
        case stopped
        case listening(port: UInt16)
        case failed(String)
    }

    @Published private(set) var state: State = .stopped

    private var listener: NWListener?
    private weak var app: AppModel?
    private var guards: [String: RequestGuard] = [:]
    private var receipts: [String: CommandReceipts] = [:]
    /// Repeats of a request that is still being carried out, by device and request id: they get its answer.
    private var running: [String: [CheckedContinuation<CompanionResponse, Never>]] = [:]
    private var open = 0
    private static let maxConnections = 8
    private let queue = DispatchQueue(label: "nook.companion.server")
    /// Connections a phone subscribed on, at most one per phone.
    private(set) var streams: [CompanionPeer] = []
    /// Phones that asked for every list of the Chats tab (`inbox` with `allow`, `CompanionFeature.chatActions`): they get
    /// the status updates and channels too, which an older phone would mix in with the chats.
    var inboxAllKinds: Set<String> = []
    /// How the last git step from a phone ended, per session (`gitAct`), until the next one starts.
    var gitOutcomes: [String: GitQuickDigest.Outcome] = [:]
    /// Phones being removed: told so, and refused from that moment on, while their key lives on just long enough to seal
    /// the message that tells them.
    private var revoking: Set<String> = []
    private var watch: AnyCancellable?
    private var conversationWatch: AnyCancellable?
    /// A look at the live conversations is planned, after one waited for a slow connection.
    private var conversationRetry = false
    /// A live update waits for a phone that is behind (`mayPush`): one more pass is on its way.
    private var streamRetry = false
    private var streamTimer: Timer?
    /// A pass of `pushTimelines` runs, and another one was asked for meanwhile.
    private var timelinePushRunning = false
    private var timelinePushAgain = false
    private var endpointCache: (at: Date, port: UInt16, list: [CompanionEndpoint])?

    func attach(app: AppModel) {
        self.app = app
        // Subscribed phones get the sessions when they change; streaming text changes the workspace many times a
        // second, so at most two looks a second (an agent's words reach the phone as they are written, not in
        // one-second jumps), and only what changed is sent. Without a live phone `pushChanges` returns at once.
        // The chats follow too (`pushChats`): a new message, someone typing, or Nook writing in one of its conversations.
        watch = app.workspace.objectWillChange.merge(with: app.workspace.timelines.objectWillChange, app.hub.changes,
                                                     ChatCaptureService.shared.objectWillChange, ChatTypingCenter.shared.objectWillChange,
                                                     app.chat.objectWillChange, ChatActionSuggestions.shared.objectWillChange,
                                                     // A session opened on the Mac no longer reads as done on the phone.
                                                     SessionVisits.shared.objectWillChange)
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.pushChanges() } }
        // The open Nook conversation follows faster: while Nook writes, the phone gets its words as the Mac shows them,
        // at most every 150 ms (`pushConversations`). Without a phone watching one, nothing is read.
        conversationWatch = app.chat.objectWillChange
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.pushConversations() } }
        apply()
        KeepAwake.shared.attach(app: app)
    }

    /// A phone is connected live right now (the Mac stays awake for it, `KeepAwake`).
    var hasLivePhone: Bool { !streams.isEmpty }

    /// Starts or stops the listener (and the relay connection) to match the settings.
    func apply() {
        if CompanionStore.shared.enabled { start() } else { stop() }
        CompanionRelayClient.shared.apply()
        KeepAwake.shared.update()
    }

    var port: UInt16 {
        let stored = UserDefaults.standard.integer(forKey: CompanionStore.portKey)
        return (1024...65535).contains(stored) ? UInt16(stored) : 0
    }

    private func start() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: .tcp, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
            listener.service = NWListener.Service(name: MachineName.local, type: CompanionConstants.bonjourType)
            listener.stateUpdateHandler = { [weak self] new in
                Task { @MainActor in self?.listenerChanged(new) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        state = .stopped
        for peer in streams { peer.transport.cancel() }
        streams = []
    }

    private func listenerChanged(_ new: NWListener.State) {
        switch new {
        case .ready:
            if let port = listener?.port?.rawValue {
                state = .listening(port: port)
                // A stable port keeps paired phones working after a restart.
                UserDefaults.standard.set(Int(port), forKey: CompanionStore.portKey)
            }
        case .failed(let error):
            state = .failed(error.localizedDescription)
            CompanionDiagnosticsLog.mac.record("listener", ["state": "failed", "error": error.localizedDescription])
            listener?.cancel()
            listener = nil
            // A taken port: pick another next time.
            UserDefaults.standard.removeObject(forKey: CompanionStore.portKey)
        default: break
        }
    }

    /// What the phone is shown to pair: the key of an open pairing window and where this Mac can be reached.
    func pairingLink() -> PairingLink? {
        guard case .listening(let port) = state else { return nil }
        let key = CompanionStore.shared.activePending() ?? CompanionStore.shared.beginPairing()
        var host = ProcessInfo.processInfo.hostName
        if !host.contains(".") { host += ".local" }
        // The other addresses go along, so a phone that cannot resolve the .local name still finds the Mac.
        let alternates = endpoints().map(\.host).filter { $0.lowercased() != host.lowercased() }
        let relay = CompanionRelayClient.shared.advertised
        return PairingLink(host: host, port: port, key: key, macName: MachineName.local, alternates: alternates,
                           relay: relay.isEmpty ? nil : relay)
    }

    /// Where phones can reach this Mac now (`CompanionEndpoints`); read again at most every 30 seconds.
    func endpoints(now: Date = Date()) -> [CompanionEndpoint] {
        guard case .listening(let port) = state else { return [] }
        if let cache = endpointCache, cache.port == port, now.timeIntervalSince(cache.at) < 30 { return cache.list }
        let list = CompanionEndpoints.current(port: port)
        endpointCache = (now, port, list)
        return list
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard open < Self.maxConnections else { connection.cancel(); return }
        open += 1
        let peer = CompanionPeer(TCPTransport(connection), counted: true)
        connection.stateUpdateHandler = { [weak self] new in
            switch new {
            case .failed, .cancelled: Task { @MainActor in self?.closed(peer) }
            default: break
            }
        }
        connection.start(queue: queue)
        expireUnlessSubscribed(peer)
        read(peer, connection: connection, reader: CompanionFrameReader())
    }

    /// A connection lives at most 30 seconds, unless the phone subscribed on it: then as long as it keeps talking.
    private func expireUnlessSubscribed(_ peer: CompanionPeer) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            Task { @MainActor in if peer.streamID == nil { peer.transport.cancel() } }
        }
    }

    private func closed(_ peer: CompanionPeer) {
        guard !peer.closed else { return }
        peer.closed = true
        if peer.counted { open = max(0, open - 1) }
        let wasLive = streams.contains { $0 === peer }
        if wasLive {
            CompanionDiagnosticsLog.mac.record("streamClosed", ["device": peer.deviceID ?? "", "via": peer.counted ? "direct" : "relay",
                                                                "quiet": String(Int(Date().timeIntervalSince(peer.lastHeard)))])
        }
        streams.removeAll { $0 === peer }
        if streams.isEmpty { streamTimer?.invalidate(); streamTimer = nil }
        if wasLive { KeepAwake.shared.update() }
    }

    private func read(_ peer: CompanionPeer, connection: NWConnection, reader: CompanionFrameReader) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            var reader = reader
            guard let self else { return }
            if let data, !data.isEmpty {
                let frames = reader.feed(data)
                if reader.overflowed { connection.cancel(); return }
                let remaining = reader
                Task { @MainActor in
                    await self.dispatch(frames, peer: peer)
                    if !complete, error == nil { self.read(peer, connection: connection, reader: remaining) } else { connection.cancel() }
                }
            } else if complete || error != nil {
                connection.cancel()
            }
        }
    }

    private func dispatch(_ frames: [Data], peer: CompanionPeer) async {
        if peer.streamID != nil {
            // A live connection: a slow request (a question to Nook) must not hold up the pings behind it.
            for frame in frames { Task { await self.respond(to: frame, peer: peer) } }
        } else {
            for frame in frames { await respond(to: frame, peer: peer) }
        }
    }

    // MARK: Through the relay

    /// A phone connected through the relay (`CompanionRelayClient`): from here on it is a connection like any other.
    func relayOpened(_ transport: CompanionTransport) -> CompanionPeer {
        let peer = CompanionPeer(transport, counted: false)
        expireUnlessSubscribed(peer)
        return peer
    }

    /// Bytes from a phone through the relay, in the order they came.
    func relayReceived(_ peer: CompanionPeer, data: Data) {
        let frames = peer.reader.feed(data)
        if peer.reader.overflowed { peer.transport.cancel(); return }
        guard !frames.isEmpty else { return }
        peer.pending = peer.pending.then { [weak self] in await self?.dispatch(frames, peer: peer) }
    }

    func relayClosed(_ peer: CompanionPeer) { closed(peer) }

    /// `compress`: the phone opens compressed answers (`CompanionRequest.compression`); a large answer is compressed
    /// before it is sealed (`CompanionWire`).
    private func send(_ response: CompanionResponse, key: Data, deviceID: String, on transport: CompanionTransport, compress: Bool = false) {
        // Only what this phone may see, and only the features it may use (`CompanionScopes`).
        let response = CompanionScopes.redact(response, granted: scopes(of: deviceID))
        guard let json = try? CompanionWire.encode(response, compress: compress),
              let sealed = try? CompanionSeal.seal(json, pairingKey: key, deviceID: deviceID, direction: .response),
              let framed = CompanionFrameReader.frame(sealed) else { return }
        transport.send(framed)
    }

    private func respond(to frame: Data, peer: CompanionPeer) async {
        let connection = peer.transport
        let store = CompanionStore.shared
        guard let claimed = CompanionSeal.claimedDevice(frame), !revoking.contains(claimed) else { connection.cancel(); return }
        // The key of a paired device, or the key of the open pairing window (which proves itself by opening the message).
        var key = CompanionStore.key(for: claimed)
        var pairing = false
        if key == nil, let pendingKey = store.activePending(), PairedDevice.identifier(forKey: pendingKey) == claimed {
            key = pendingKey
            pairing = true
        }
        guard let key, let plain = try? CompanionSeal.open(frame, pairingKey: key, direction: .request),
              let request = try? CompanionWire.decode(CompanionRequest.self, from: plain) else {
            connection.cancel()
            return
        }
        // A phone that bound its device key signs every request with it (`CompanionDeviceKey`): without a valid signature
        // the pairing key alone (a copy of it) is not enough.
        if !pairing, CompanionDeviceKey.needsSignature(request.op), let deviceKey = store.deviceKey(of: claimed),
           !CompanionDeviceKey.verify(envelope: frame, publicKey: deviceKey) {
            CompanionDiagnosticsLog.mac.record("refused", ["op": request.op.rawValue, "error": "signature", "device": claimed])
            send(.failure(request.id, .notAllowedFromPhone, message: "signature"), key: key, deviceID: claimed, on: connection)
            return
        }
        // Remember compression once the phone advertises it: a later ping or request without `compression: true`
        // must never silently turn compression back off on a subscribed stream.
        if request.compression == true { peer.compression = true }
        let compress = request.compression == true || peer.compression
        peer.lastHeard = Date()
        // What this phone may do is decided on the Mac (Settings › Connections › iPhone); anything else is refused before it runs.
        if !pairing, !CompanionScopes.allows(request.op, granted: scopes(of: claimed)) {
            CompanionDiagnosticsLog.mac.record("refused", ["op": request.op.rawValue, "error": "scope", "device": claimed])
            send(.failure(request.id, .notAllowedFromPhone, message: "scope"), key: key, deviceID: claimed, on: connection, compress: compress)
            return
        }
        let keeps = !pairing && CommandReceipts.keeps(request.op)
        if keeps {
            // A repeat of a request that changes something (its answer got lost, or it waited in the phone's outbox):
            // the answer it got, without doing it again; while the first is still being carried out, its answer once
            // it is there.
            switch receipts[claimed, default: CommandReceipts()].begin(request.id, now: Date()) {
            case .answered(let earlier):
                let refusal = guards[claimed, default: RequestGuard()].admitRetry(request, now: Date())
                send(refusal.map { Self.refusal(request.id, $0) } ?? earlier, key: key, deviceID: claimed, on: connection, compress: compress)
                return
            case .running:
                if let refusal = guards[claimed, default: RequestGuard()].admitRetry(request, now: Date()) {
                    send(Self.refusal(request.id, refusal), key: key, deviceID: claimed, on: connection, compress: compress)
                    return
                }
                let slot = claimed + "|" + request.id
                let earlier = await withCheckedContinuation { continuation in
                    running[slot, default: []].append(continuation)
                }
                send(earlier, key: key, deviceID: claimed, on: connection, compress: compress)
                return
            case .new:
                break
            }
        }
        // The guard lives per device and is changed in place: a repeated id or a burst is refused from here on.
        if let refusal = guards[claimed, default: RequestGuard()].admit(request, now: Date()) {
            if keeps { receipts[claimed]?.cancel(request.id) }
            CompanionDiagnosticsLog.mac.record("refused", ["op": request.op.rawValue, "error": refusal.rawValue, "device": claimed,
                                                           "skew": String(Int(Date().timeIntervalSince1970 - request.sent))])
            send(Self.refusal(request.id, refusal), key: key, deviceID: claimed, on: connection, compress: compress)
            return
        }
        // Whether the app is in front on the phone (`CompanionFeature.foreground`): a phone in front gets no pushes for
        // what its live connection already shows.
        if let foreground = request.foreground, request.op == .subscribe || request.op == .ping {
            // Back in front with a session open: you see it again, so what it finished meanwhile is no longer news.
            if foreground, peer.foreground == false, let open = peer.watch { Self.visit(open) }
            peer.foreground = foreground
        }

        if pairing {
            guard request.op == .hello, store.completePairing(name: request.text ?? "") != nil else {
                send(.failure(request.id, .badRequest), key: key, deviceID: claimed, on: connection, compress: compress)
                return
            }
            audit("paired", request.text ?? "iPhone")
            CompanionDiagnosticsLog.mac.record("paired", ["device": claimed, "relay": peer.counted ? "no" : "yes"])
        } else {
            store.touch(claimed)
        }
        if [CompanionOp.hello, .list, .subscribe].contains(request.op) {
            store.noteVersions(device: claimed, protocolVersion: request.protocolVersion,
                               appVersion: CompanionProtocol.cleanVersion(request.appVersion))
        }
        if request.op == .subscribe, !pairing {
            subscribe(peer, request: request, deviceID: claimed, key: key)
            return
        }
        let response = await handle(request, deviceID: claimed)
        if keeps {
            receipts[claimed, default: CommandReceipts()].finish(request.id, response, now: Date())
            // Failed in passing: the phone may send the same id again (its outbox does), and it must get through.
            if !CommandReceipts.settles(response) { guards[claimed]?.forget(request) }
            // Repeats that came while it ran get the same answer.
            for waiter in running.removeValue(forKey: claimed + "|" + request.id) ?? [] { waiter.resume(returning: response) }
        }
        send(response, key: key, deviceID: claimed, on: connection, compress: compress)
    }

    /// A refusal; a `stale` one says the Mac's time, so the phone can correct for its clock (`CompanionFeature.clock`).
    private static func refusal(_ id: String, _ error: CompanionError, now: Date = Date()) -> CompanionResponse {
        var response = CompanionResponse.failure(id, error)
        if error == .stale { response.macTime = now.timeIntervalSince1970 }
        return response
    }

    // MARK: Live connections

    /// Whether a push to this phone can be left out: it is connected live and in front, so it already shows what the push
    /// would say (`ForegroundPolicy`).
    func phoneInFront(_ deviceID: String, now: Date = Date()) -> Bool {
        streams.contains { peer in
            peer.deviceID == deviceID && ForegroundPolicy.skipsPush(live: true, foreground: peer.foreground, lastHeard: peer.lastHeard, now: now)
        }
    }

    /// The Mac removes this phone: tells it over its live connections (`CompanionFeature.revoke`), so it says "pair again"
    /// instead of looking for the Mac forever. Must run before the phone's key and device are gone (the answer is sealed
    /// with the key, and redacted by its scopes). True when a live connection was told.
    @discardableResult
    func revoke(_ deviceID: String) -> Bool {
        revoking.insert(deviceID)
        var told = false
        for peer in streams where peer.deviceID == deviceID {
            guard let key = peer.key, let id = peer.streamID else { continue }
            peer.seq += 1
            var response = CompanionResponse(id: id, ok: false, error: .notAllowedFromPhone, seq: peer.seq)
            response.revoked = true
            send(response, key: key, deviceID: deviceID, on: peer.transport)
            told = true
        }
        if told { CompanionDiagnosticsLog.mac.record("revoked", ["device": deviceID]) }
        return told
    }

    /// The phone is gone (its key removed): a new pairing of the same key would start clean.
    func forgetRevoked(_ deviceID: String) {
        revoking.remove(deviceID)
    }

    /// Keeps the connection open for this phone and answers like `list`; from now on the sessions follow by themselves.
    private func subscribe(_ peer: CompanionPeer, request: CompanionRequest, deviceID: String, key: Data) {
        guard let app else { send(.failure(request.id, .failed), key: key, deviceID: deviceID, on: peer.transport); return }
        // One live connection per phone: a newer one (another network, the app restarted) replaces the older.
        for old in streams where old !== peer && old.deviceID == deviceID { old.transport.cancel() }
        streams.removeAll { $0 !== peer && $0.deviceID == deviceID }
        peer.deviceID = deviceID
        peer.key = key
        peer.streamID = request.id
        peer.deltas = request.deltas == true
        peer.seq = 0
        CompanionDiagnosticsLog.mac.record("subscribed", ["device": deviceID, "via": peer.counted ? "direct" : "relay",
                                                          "protocol": request.protocolVersion.map { String($0) } ?? "1"])
        let sessions = digests(app, fullControl: scopes(of: deviceID).contains(.fullControl))
        peer.sent = sessions
        if !streams.contains(where: { $0 === peer }) { streams.append(peer) }
        KeepAwake.shared.update()
        send(Self.versioned(CompanionResponse(id: request.id, ok: true, macName: MachineName.local, sessions: sessions,
                                              features: CompanionFeature.all, endpoints: endpoints(),
                                              relay: CompanionRelayClient.shared.advertised)),
             key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
        if streamTimer == nil {
            // Closes connections that went quiet (a phone that left without saying so) and catches changes the
            // workspace does not announce (agents in a terminal).
            streamTimer = Timer.scheduledCoalesced(withTimeInterval: 5) { [weak self] _ in
                Task { @MainActor in self?.checkStreams() }
            }
        }
    }

    private func checkStreams(now: Date = Date()) {
        let paired = Set(CompanionStore.shared.devices.map(\.id))
        for peer in streams where now.timeIntervalSince(peer.lastHeard) > CompanionTiming.streamIdle
            || !paired.contains(peer.deviceID ?? "") {
            peer.transport.cancel()
        }
        pushChanges()
    }

    /// Sends every subscribed phone the sessions, when they changed since it last got them.
    private func pushChanges() {
        guard let app, !streams.isEmpty else { return }
        var byControl: [Bool: [SessionDigest]] = [:]
        for peer in streams {
            guard let key = peer.key, let deviceID = peer.deviceID, let id = peer.streamID, mayPush(peer) else { continue }
            let fullControl = scopes(of: deviceID).contains(.fullControl)
            let sessions = byControl[fullControl] ?? {
                let built = digests(app, fullControl: fullControl)
                byControl[fullControl] = built
                return built
            }()
            guard peer.sent != sessions else { continue }
            peer.seq += 1
            let previous = peer.sent
            peer.sent = sessions
            if peer.deltas, let previous,
               case .delta(let changed, let removed, let order) = SessionListDelta.change(from: previous, to: sessions)
            {
                var update = CompanionResponse(id: id, ok: true, seq: peer.seq)
                update.sessionsChanged = changed.isEmpty ? nil : changed
                update.sessionsRemoved = removed.isEmpty ? nil : removed
                update.sessionsOrder = order
                send(update, key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
                continue
            }
            send(CompanionResponse(id: id, ok: true, sessions: sessions, seq: peer.seq), key: key, deviceID: deviceID, on: peer.transport,
                 compress: peer.compression)
        }
        pushTimelines()
        pushChats()
    }

    // MARK: Chats, live

    /// Sends every live phone the Chats tab's list, Nook's conversations and the open chat's messages when they changed
    /// since it last got them (`CompanionFeature.liveChats`), each only to a phone that may see it. Each is made once per
    /// pass and only when a phone may see it, so a Mac without such a phone does no work here.
    private func pushChats() {
        guard let app, !streams.isEmpty else { return }
        var inboxes: [Bool: CompanionResponse] = [:]
        var conversations: [ChatDigest]?
        var lines: [String: (lines: [InboxLine], typing: [InboxTypist], more: Bool)?] = [:]
        for peer in streams {
            guard let key = peer.key, let deviceID = peer.deviceID, let id = peer.streamID, mayPush(peer) else { continue }
            let granted = scopes(of: deviceID)
            var update = CompanionResponse(id: id, ok: true)
            var changed = false
            if granted.contains(.chats) {
                let allKinds = inboxAllKinds.contains(deviceID)
                if inboxes[allKinds] == nil { inboxes[allKinds] = liveInbox(app: app, allKinds: allKinds) }
                let inbox = inboxes[allKinds]
                if let list = inbox?.inbox, list != peer.sentInbox {
                    // The first pass after subscribing only takes note: the phone asks for the inbox itself then.
                    if peer.sentInbox != nil {
                        update.inbox = list
                        update.message = inbox?.message
                        changed = true
                    }
                    peer.sentInbox = list
                }
                if let chat = peer.watchChat {
                    if lines[chat] == nil { lines[chat] = .some(liveChatLines(chat)) }
                    if let current = lines[chat] ?? nil,
                       current.lines != peer.sentChatLines || current.typing != (peer.sentChatTyping ?? []) {
                        update.inboxLines = current.lines
                        update.inboxTyping = current.typing
                        update.inboxChat = chat
                        update.inboxMore = current.more
                        if current.lines != peer.sentChatLines, let entry = inboxEntry(chat) {
                            // A new message in the chat the phone shows: what Nook could do for it (gated).
                            lookForSuggestion(chat: entry, app: app)
                        }
                        peer.sentChatLines = current.lines
                        peer.sentChatTyping = current.typing
                        changed = true
                    }
                }
            }
            if granted.contains(.nookChat) {
                if conversations == nil { conversations = chats(CompanionRequest(op: .chats), app: app).conversations ?? [] }
                if let list = conversations, list != peer.sentConversations {
                    if peer.sentConversations != nil {
                        update.conversations = list
                        update.conversationsArchived = archivedConversations(app)
                        changed = true
                    }
                    peer.sentConversations = list
                }
            }
            guard changed else { continue }
            peer.seq += 1
            update.seq = peer.seq
            send(update, key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
        }
        pushConversations()
    }

    /// Sends every phone that has one of Nook's conversations open (`watchConversation`) its messages when they changed
    /// since it last got them, only to a phone that may see Nook's chats.
    private func pushConversations() {
        guard let app, streams.contains(where: { $0.watchConversation != nil }) else { return }
        var read: [String: [ChatLine]] = [:]
        var heldBack = false
        for peer in streams {
            guard let conversation = peer.watchConversation, let key = peer.key, let deviceID = peer.deviceID,
                  let id = peer.streamID else { continue }
            let granted = scopes(of: deviceID)
            guard granted.contains(.nookChat) else { continue }
            let cacheKey = "\(conversation)|\(granted.contains(.approve))|\(granted.contains(.fullControl))"
            if read[cacheKey] == nil {
                guard let uuid = UUID(uuidString: conversation), let found = app.chat.conversation(uuid) else {
                    peer.watchConversation = nil
                    peer.sentMessages = nil
                    continue
                }
                read[cacheKey] = lines(found, app: app, granted: granted)
                // Nook's answer just ended: what it could do next (gated, so once per answer).
                Self.lookForSuggestion(conversation: uuid, app: app)
            }
            guard let messages = read[cacheKey], messages != peer.sentMessages else { continue }
            // The network has not taken the last updates yet (a slow or shaky connection): wait, and send everything
            // that changed meanwhile as one update once it has, so the phone never falls further and further behind.
            if peer.transport.pending > Self.conversationBacklog {
                heldBack = true
                continue
            }
            var update = CompanionResponse(id: id, ok: true, seq: peer.seq + 1, messagesConversation: conversation)
            switch ConversationDelta.change(from: peer.sentMessages, to: messages) {
            case .same:
                peer.sentMessages = messages
                continue
            case .append(let words):
                update.messageAppend = words
            case .tail(let after, let lines):
                update.messages = lines
                update.messagesAfter = after
            }
            peer.sentMessages = messages
            peer.seq += 1
            send(update, key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
        }
        // Nothing else may change after the last words (the answer is done): look again shortly.
        if heldBack, !conversationRetry {
            conversationRetry = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.conversationRetry = false
                self?.pushConversations()
            }
        }
    }

    /// Whether a live update goes to this phone now (`StreamBackpressure`). A phone that is behind gets nothing new until
    /// its connection took what waits: what it was not sent stays unsent (`sent…` is left alone), so the next pass sends
    /// all that changed as one update, and memory never grows with a slow phone. A connection stuck for too long is
    /// dropped: the phone connects again and starts from a fresh snapshot.
    private func mayPush(_ peer: CompanionPeer) -> Bool {
        switch StreamBackpressure.verdict(pending: peer.transport.pending, heldSince: peer.heldSince) {
        case .send:
            peer.heldSince = nil
            return true
        case .wait:
            if peer.heldSince == nil { peer.heldSince = Date() }
            if !streamRetry {
                streamRetry = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    self?.streamRetry = false
                    self?.pushChanges()
                }
            }
            return false
        case .drop:
            CompanionDiagnosticsLog.mac.record("streamStuck", ["device": peer.deviceID ?? "", "pending": String(peer.transport.pending)])
            peer.transport.cancel()
            return false
        }
    }

    /// More than this waiting on a phone's connection and the live conversation waits for it (`pushConversations`).
    static let conversationBacklog = 24 * 1024

    // MARK: The open session, live

    /// The phone opened a session (or closed it, `session` nil): from now on its conversation follows over the live
    /// connection (`pushTimelines`). Answered with the whole recent conversation, which every later update builds on.
    private func watchSession(_ request: CompanionRequest, deviceID: String, app: AppModel) async -> CompanionResponse {
        let peer = streams.first { $0.deviceID == deviceID }
        // Opening a session on the phone is a look at it, as on the Mac (`SessionVisits`): it no longer reads as done,
        // here or there, and neither does the one the phone leaves (the Mac marks the one you switch away from too).
        if let left = peer?.watch, left != request.session { Self.visit(left) }
        guard let session = request.session else {
            peer?.watch = nil
            peer?.sentTimeline = []
            return CompanionResponse(id: request.id, ok: true)
        }
        guard let entries = await timelineEntries(session, app: app) else { return .failure(request.id, .unknownSession) }
        // The phone shows the session's composer: a suggestion for the next message is written as the Mac's composer on
        // screen asks for one (gated the same way, at most once per turn).
        if let id = UUID(uuidString: session) {
            app.workspace.requestNextPrompt(id, composerEmpty: true)
            // And what Nook could do next for it, as the suggestion bar over the Mac's composer looks.
            Self.lookForSuggestion(session: id, app: app)
        }
        Self.visit(session)
        if let peer {
            peer.watch = session
            peer.sentTimeline = entries
        }
        // The phone still has the conversation up to `item` (from its cache): only what came after goes
        // (`CompanionFeature.resume`).
        if let resumed = TimelineDelta.resume(entries, from: request.item) {
            return CompanionResponse(id: request.id, ok: true, timeline: resumed.entries, timelineSession: session,
                                     timelineAfter: resumed.after)
        }
        return CompanionResponse(id: request.id, ok: true, timeline: entries, timelineSession: session)
    }

    /// Sends every phone that has a session open what changed in its conversation: only the entries after the last one
    /// it has alike (`TimelineDelta`), or the whole conversation when they share none. Runs one pass at a time; a change
    /// during a pass asks for one more. Without a phone watching, it costs nothing.
    private func pushTimelines() {
        guard let app, streams.contains(where: { $0.watch != nil }) else { return }
        guard !timelinePushRunning else { timelinePushAgain = true; return }
        timelinePushRunning = true
        Task { @MainActor in
            repeat {
                timelinePushAgain = false
                for peer in streams {
                    guard let session = peer.watch, let key = peer.key, let deviceID = peer.deviceID, let id = peer.streamID,
                          mayPush(peer), let entries = await timelineEntries(session, app: app),
                          peer.watch == session, entries != peer.sentTimeline else { continue }
                    // A turn that just ended: its suggestion for the next message, as the composer on the Mac asks.
                    if let run = UUID(uuidString: session) {
                        app.workspace.requestNextPrompt(run, composerEmpty: true)
                        Self.lookForSuggestion(session: run, app: app)
                    }
                    if peer.deltas, let append = TimelineDelta.append(from: peer.sentTimeline, to: entries) {
                        peer.seq += 1
                        peer.sentTimeline = entries
                        var update = CompanionResponse(id: id, ok: true, seq: peer.seq, timelineSession: session)
                        update.timelineAppend = append
                        send(update, key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
                        continue
                    }
                    let change = TimelineDelta.delta(from: peer.sentTimeline, to: entries)
                    // A tail too big for one answer goes whole instead, which `newestFitting` already cut to size.
                    let fits = CompanionPolicy.newestFitting(change.entries).count == change.entries.count
                    peer.seq += 1
                    peer.sentTimeline = entries
                    send(CompanionResponse(id: id, ok: true, timeline: fits ? change.entries : entries, seq: peer.seq,
                                           timelineSession: session, timelineAfter: fits ? change.after : nil),
                         key: key, deviceID: deviceID, on: peer.transport, compress: peer.compression)
                }
            } while timelinePushAgain
            timelinePushRunning = false
        }
    }

    /// Your words from the phone, with the pictures that came along as paths below them; nil when there are neither,
    /// or a picture is not one the phone may send.
    private static func message(_ request: CompanionRequest) -> String? {
        let hasImages = request.images?.isEmpty == false || request.attachments?.isEmpty == false
        guard let words = CompanionPolicy.cleanMessage(request.text ?? "") ?? (hasImages ? "" : nil),
              let pictured = CompanionImages.attach(request.images, to: words) else { return nil }
        return CompanionFiles.attach(request.attachments, images: request.images, to: pictured)
    }

    /// What a paired phone may do; nothing beyond keeping the connection for a key without a device.
    func scopes(of deviceID: String) -> Set<CompanionScope> {
        CompanionStore.shared.devices.first { $0.id == deviceID }?.grantedScopes ?? []
    }

    /// Ends a phone's live connections, so it connects again and learns what it may do now.
    func dropStreams(for deviceID: String) {
        for peer in streams where peer.deviceID == deviceID { peer.transport.cancel() }
    }

    func audit(_ action: String, _ detail: String) {
        app?.store.audit(tool: "companion_" + action, args: detail, result: "ok")
    }

    // MARK: Requests

    private func handle(_ request: CompanionRequest, deviceID: String) async -> CompanionResponse {
        guard let app else { return .failure(request.id, .failed) }
        let workspace = app.workspace
        let macName = MachineName.local
        let fullControl = scopes(of: deviceID).contains(.fullControl)
        switch request.op {
        case .hello, .list, .subscribe:
            return Self.versioned(CompanionResponse(id: request.id, ok: true, macName: macName,
                                                    sessions: digests(app, fullControl: fullControl),
                                                    features: CompanionFeature.all, endpoints: endpoints(),
                                                    relay: CompanionRelayClient.shared.advertised))
        case .ping:
            return CompanionResponse(id: request.id, ok: true)
        case .machine, .tunnel:
            // A Mac does not run another computer's sessions yet (Nook on Windows and Linux does), and pairs only phones.
            return .failure(request.id, .notAllowedFromPhone)
        case .requestUpdate:
            // Only opens the update panel, where installing stays a click on the Mac; nothing is installed from here.
            let updater = AppUpdater.shared
            if case .unavailable = updater.phase { return CompanionResponse(id: request.id, ok: true, message: "unavailable") }
            guard updater.available != nil else { return CompanionResponse(id: request.id, ok: true, message: "none") }
            updater.showPanel()
            audit("update_request", CompanionStore.shared.devices.first { $0.id == deviceID }?.name ?? "")
            return CompanionResponse(id: request.id, ok: true, message: "available")
        case .installUpdate:
            return installUpdate(request, app: app, deviceID: deviceID)
        case .register:
            if request.item == FCMToken.service {
                // Nook on Android: a Firebase token, whose pushes go through the relay (`RelayPushRequest.service`).
                guard let token = request.text, FCMToken.valid(token) else { return .failure(request.id, .badRequest) }
                CompanionStore.shared.setPush(device: deviceID, token: token, production: true, service: FCMToken.service)
                audit("push_registered", CompanionStore.shared.devices.first { $0.id == deviceID }?.name ?? "")
                return CompanionResponse(id: request.id, ok: true, macName: macName,
                                         message: RelayPushClient.shared.reachable && CompanionStore.shared.push.enabled ? "push" : "nopush")
            }
            // The token goes into a URL on Apple's host: only hex is accepted.
            guard let token = request.text, APNsJWT.validToken(token) else { return .failure(request.id, .badRequest) }
            CompanionStore.shared.setPush(device: deviceID, token: token.lowercased(), production: request.item != "development")
            audit("push_registered", CompanionStore.shared.devices.first { $0.id == deviceID }?.name ?? "")
            return CompanionResponse(id: request.id, ok: true, macName: macName,
                                     message: CompanionNotifier.canSendAlerts && CompanionStore.shared.push.enabled ? "push" : "nopush")
        case .unregister:
            CompanionStore.shared.setPush(device: deviceID, token: nil, production: nil)
            return CompanionResponse(id: request.id, ok: true)
        case .liveActivity:
            guard let live = request.live, live.isValid else { return .failure(request.id, .badRequest) }
            CompanionStore.shared.applyLive(device: deviceID, live)
            if live.kind == .off || live.kind == .pushToStart {
                audit(live.kind == .off ? "live_off" : "live_registered", CompanionStore.shared.devices.first { $0.id == deviceID }?.name ?? "")
            }
            CompanionNotifier.shared.refreshLiveActivities()
            return CompanionResponse(id: request.id, ok: true, macName: macName,
                                     message: CompanionNotifier.canSendLiveActivities && CompanionStore.shared.push.enabled ? "push" : "nopush")
        case .decide:
            // An agent in a terminal on the Mac, or a request through the workspace bridge.
            if let session = request.session, CompanionAgents.handles(session) {
                let allow = request.allow == true
                // On a denial the request's text is the reason you gave with it.
                if let error = CompanionAgents.decide(app, session: session, item: request.item ?? "", allow: allow,
                                                      always: request.decision == ApprovalChoice.always.rawValue,
                                                      fullControl: fullControl,
                                                      reason: allow ? "" : request.text ?? "") {
                    return .failure(request.id, error)
                }
                return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl))
            }
            guard let runID = request.session.flatMap(UUID.init(uuidString:)), workspace.run(runID) != nil else {
                return .failure(request.id, .unknownSession)
            }
            // Decided before (a retry after a restart of Nook): answered as the first time.
            let command = SessionCommand.phone(request.id)
            if workspace.commandReceipt(command) != nil {
                return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl))
            }
            guard let pending = workspace.approvals[runID]?.first(where: { $0.id == request.item }) else {
                return .failure(request.id, .unknownItem)
            }
            let allow = request.allow == true
            if allow, !canAllow(pending, fullControl: fullControl) { return .failure(request.id, .notAllowedFromPhone) }
            _ = workspace.claimCommand(command, provisional: .decided)
            // "Always allow" (`CompanionFeature.agentsTab`) where the agent can remember it; else allow this once.
            let always = allow && request.decision == ApprovalChoice.always.rawValue && pending.canAlways
            app.approvals.decide(run: runID, requestID: pending.id, allow ? (always ? .always : .allow) : .deny, source: .phone,
                                 reason: allow ? "" : request.text ?? "")
            workspace.recordCommand(command, .decided)
            return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl))
        case .answer:
            guard let runID = request.session.flatMap(UUID.init(uuidString:)), workspace.run(runID) != nil else {
                return .failure(request.id, .unknownSession)
            }
            let command = SessionCommand.phone(request.id)
            if workspace.commandReceipt(command) != nil {
                return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl))
            }
            guard let question = workspace.questions[runID]?.first(where: { $0.id == request.item }) else {
                return .failure(request.id, .unknownItem)
            }
            // Every question at once, with multi-select (`CompanionFeature.agentsTab`).
            if let answered = answerAll(request, runID: runID, pending: question, deviceID: deviceID, app: app) { return answered }
            guard question.questions.count == 1, let first = question.questions.first,
                  let text = CompanionPolicy.cleanMessage(request.text ?? "") else {
                return .failure(request.id, .notAllowedFromPhone)
            }
            // A free answer only where the agent accepts one; otherwise it has to be one of the options.
            if !first.allowsOther, !first.options.contains(where: { $0.label == text }) { return .failure(request.id, .badRequest) }
            _ = workspace.claimCommand(command, provisional: .answered)
            workspace.answer(runID, questionID: question.id, answers: [first.id: [text]])
            workspace.recordCommand(command, .answered)
            audit("answer", workspace.run(runID)?.title ?? "")
            return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl))
        case .send:
            // An agent outside Nook (the Claude app, a terminal): answered as on the Mac, by continuing it in Nook.
            if let session = request.session, CompanionAgents.handles(session) {
                guard let text = Self.message(request) else { return .failure(request.id, .badRequest) }
                if let error = await CompanionAgents.send(app, session: session, text: text) { return .failure(request.id, error) }
                audit("send", session)
                return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl), message: "sent")
            }
            guard let runID = request.session.flatMap(UUID.init(uuidString:)), let run = workspace.run(runID) else {
                return .failure(request.id, .unknownSession)
            }
            let command = SessionCommand.phone(request.id, turn: request.turn)
            // Sent before (from the phone's outbox, after a restart of Nook): the first outcome, nothing sent twice.
            if let earlier = workspace.commandReceipt(command) {
                return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl),
                                         message: earlier.outcome.rawValue)
            }
            guard let text = Self.message(request) else { return .failure(request.id, .badRequest) }
            // While it works: into the running turn when the phone asks to steer, that turn is still the one the phone saw
            // and it can take it (as the Mac's composer steers), else in line for after the turn.
            // `/clear`, and the message after it, start a new conversation as on the Mac (`FreshConversation`).
            let outcome = workspace.message(runID, text: text, steer: request.steer == true, command: command)
            audit(outcome == .steered ? "steer" : "send", run.title)
            return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl),
                                     message: outcome.rawValue)
        case .stop:
            guard let runID = request.session.flatMap(UUID.init(uuidString:)), let run = workspace.run(runID) else {
                return .failure(request.id, .unknownSession)
            }
            // Only the turn the phone saw: a Stop that comes late or again never stops work that started after it.
            let outcome = workspace.stop(runID, command: SessionCommand.phone(request.id, turn: request.turn))
            if outcome == .stopped { audit("stop", run.title) }
            return CompanionResponse(id: request.id, ok: true, sessions: digests(app, fullControl: fullControl),
                                     message: outcome == .stale ? outcome.rawValue : nil)
        case .options:
            return await launchOptions(request, deviceID: deviceID, app: app)
        case .start:
            return await launch(request, deviceID: deviceID, app: app)
        case .timeline:
            return await timeline(request, app: app)
        case .watch:
            return await watchSession(request, deviceID: deviceID, app: app)
        case .diff:
            return await diff(request, app: app)
        case .terminals:
            return terminals(request, app: app)
        case .files:
            return await files(request, app: app)
        case .manage:
            return manage(request, deviceID: deviceID, app: app)
        case .chats:
            return chats(request, app: app)
        case .chat:
            return chat(request, deviceID: deviceID, app: app)
        case .ask:
            return ask(request, deviceID: deviceID, app: app)
        case .chatStop:
            return stopChat(request, deviceID: deviceID, app: app)
        case .chatAct:
            return chatAct(request, deviceID: deviceID, app: app)
        case .chatSearch:
            return chatSearch(request, app: app)
        case .chatConfirm:
            return await chatConfirm(request, deviceID: deviceID, app: app)
        case .nookComposer:
            return await nookComposer(request, deviceID: deviceID, app: app)
        case .nookComposerSet:
            // Changing what Nook may do and read acts for you, as managing a session does.
            guard scopes(of: deviceID).contains(.operate) else { return .failure(request.id, .notAllowedFromPhone) }
            return await setNookComposer(request, deviceID: deviceID, app: app)
        case .suggestionAct:
            return suggestionAct(request, app: app)
        case .git:
            return await gitQuick(request, app: app)
        case .gitAct:
            return await gitAct(request, app: app)
        case .tasks:
            return scheduledTasks(request, app: app)
        case .taskAct:
            return taskAct(request, app: app)
        case .home:
            return home(request, app: app)
        case .usage:
            return usage(request, app: app)
        case .music:
            return music(request, app: app)
        case .inbox:
            if request.allow == true { inboxAllKinds.insert(deviceID) } else { inboxAllKinds.remove(deviceID) }
            return inbox(request, app: app, allKinds: request.allow == true)
        case .inboxChat:
            return await inboxChat(request, app: app)
        case .inboxSend:
            return await inboxSend(request, app: app)
        case .inboxMark:
            return inboxMark(request, app: app, allKinds: inboxAllKinds.contains(deviceID))
        case .inboxAct:
            return await inboxAct(request, app: app, allKinds: inboxAllKinds.contains(deviceID))
        case .inboxOlder:
            return await inboxOlder(request, app: app)
        case .inboxMedia:
            return await inboxMedia(request)
        case .inboxInfo:
            return inboxInfo(request, app: app)
        case .inboxSearch:
            return inboxSearch(request, app: app)
        case .watchChat:
            return await watchChat(request, deviceID: deviceID, app: app)
        case .watchConversation:
            return watchConversation(request, deviceID: deviceID, app: app)
        case .avatars:
            return await avatars(request)
        case .pulls:
            return pulls(request, app: app)
        case .pull:
            return await pull(request, app: app)
        case .pullAct:
            return await pullAct(request, app: app)
        case .pullWork:
            return await pullWork(request, app: app)
        case .issues:
            return issues(request)
        case .notifySettings:
            return notifySettings(request, deviceID: deviceID, app: app)
        case .notifySet:
            return notifySet(request, deviceID: deviceID, app: app)
        case .history:
            return history(request, deviceID: deviceID, app: app)
        case .fileData:
            return await fileData(request, app: app)
        case .servers:
            return await previewServers(request, app: app)
        case .preview:
            return await preview(request, app: app)
        case .entry:
            return await entry(request, app: app)
        case .bindKey:
            guard let text = request.text, let publicKey = Data(base64Encoded: text),
                  CompanionDeviceKey.isValidPublicKey(publicKey) else { return .failure(request.id, .badRequest) }
            let bound = CompanionStore.shared.bindKey(device: deviceID, publicKey: publicKey)
            if bound { audit("device_key", CompanionStore.shared.devices.first { $0.id == deviceID }?.name ?? "") }
            return CompanionResponse(id: request.id, ok: true, message: bound ? "bound" : "other")
        }
    }

    /// An answer to `hello`, `list` or `subscribe`, with the versions this Mac speaks (`CompanionProtocol`).
    private static func versioned(_ response: CompanionResponse) -> CompanionResponse {
        var response = response
        response.protocolVersion = CompanionProtocol.version
        response.oldestPhone = CompanionProtocol.oldestPhone
        response.appVersion = CompanionProtocol.appVersion
        // What this computer is, so a phone paired with Nook on Windows or Linux too shows each with its own icon.
        response.platform = CompanionPlatform.wireMac
        return response
    }

    private func canAllow(_ pending: PendingPermission, fullControl: Bool = false) -> Bool {
        var safe: Bool?
        if let command = (pending.input.object as? [String: Any])?["command"] as? String {
            safe = CommandRisk.assess(command).level == .safe
        }
        return CompanionPolicy.canAllow(tool: pending.tool, commandIsSafe: safe, fullControl: fullControl)
    }

    /// Workspace sessions, then agents running in a terminal and bridge requests (`CompanionAgents`).
    func digests(_ app: AppModel, fullControl: Bool = false) -> [SessionDigest] {
        Self.placed(digests(app.workspace, fullControl: fullControl)
                    + CompanionAgents.digests(app, fullControl: fullControl, unseen: { self.unseen($0, finished: $1) }),
                    app: app)
    }

    /// The sessions with their place in the Mac's Agents list (`SessionListPlace`): the same rows, sections, order and
    /// nesting as the sidebar draws (`AppModel.agentListEntries`, `InboxLayout.sections`, with your pins, order, Show
    /// working and Group by project), so the phone's list is the Mac's. The rows are kept (`AgentListMemo`), so this is
    /// cheap on every update.
    static func placed(_ digests: [SessionDigest], app: AppModel) -> [SessionDigest] {
        let store = InboxStore.shared
        let entries = app.agentListEntries(selected: "")
        let rows = entries.running.map { InboxRow($0, store: store, finished: FinishedSessions.shared, workspace: app.workspace) }
        let sections = InboxLayout.sections(rows: rows, state: store.state, showWorking: store.showWorking, now: Date(),
                                            settledLimit: .max)
        var places: [String: SessionListPlace] = [:]
        // What each row changed, for the third line of the phone's row as the sidebar's (`AgentRowLayout`).
        var changes: [String: (added: Int, removed: Int)] = [:]
        for item in entries.running where item.linesAdded + item.linesRemoved > 0 {
            changes[item.id] = (item.linesAdded, item.linesRemoved)
        }
        var lines: [String: (added: Int, removed: Int)] = [:]
        var rank = 0
        for section in sections {
            for entry in section.rows {
                // A session Nook runs is "run:<id>" in the list and "<id>" on the phone; an agent in a terminal is its own id
                // in the list and "terminal:<id>" on the phone.
                let id = entry.id.hasPrefix("run:") ? String(entry.id.dropFirst(4)) : CompanionAgents.terminalPrefix + entry.id
                places[id] = SessionListPlace(shelf: section.kind.rawValue, rank: rank, depth: entry.depth > 0 ? entry.depth : nil,
                                              grouped: store.groupByProject ? true : nil)
                if let change = changes[entry.id] { lines[id] = change }
                rank += 1
            }
        }
        guard !places.isEmpty else { return digests }
        return digests.map { digest in
            var digest = digest
            digest.place = places[digest.id]
            if let change = lines[digest.id] {
                digest.linesAdded = change.added
                digest.linesRemoved = change.removed
            }
            return digest
        }
    }

    /// Whether any session works or waits for you, as the digests would say (`KeepAwakePolicy.isBusy`), without making
    /// them: keeping the Mac awake asks every two seconds while sessions change, and needs none of their text.
    func anyBusy(_ app: AppModel) -> Bool {
        let workspace = app.workspace
        let now = Date()
        let runs = workspace.newestRuns(CompanionHistory.liveCount)
        let working = runs.contains { run in
            let waiting = !(workspace.approvals[run.id] ?? []).isEmpty || !(workspace.questions[run.id] ?? []).isEmpty
            return KeepAwakePolicy.isBusy(attention: String(describing: workspace.attention(run, unseen: false, now: now)),
                                          waiting: waiting)
        }
        return working || CompanionAgents.digests(app).contains {
            KeepAwakePolicy.isBusy(attention: $0.attention, waiting: !$0.items.isEmpty)
        }
    }

    private func digests(_ workspace: WorkspaceManager, fullControl: Bool = false) -> [SessionDigest] {
        let now = Date()
        let runs = workspace.newestRuns(CompanionHistory.liveCount)
        return runs.map { digest($0, workspace: workspace, now: now, fullControl: fullControl) }
    }

    /// The sessions a phone has open in front right now: they never read as done, as the session open on the Mac never
    /// does. A phone in the background with a session open does not count, so what finishes meanwhile is news.
    var watchedSessions: Set<String> { Set(streams.filter { $0.foreground != false }.compactMap(\.watch)) }

    /// The id the Mac's Agents list keeps visits under (`SessionVisits`) for a session the phone names: "run:<uuid>" for
    /// a session Nook runs, the bare id for an agent in a terminal.
    static func visitID(_ session: String) -> String {
        if session.hasPrefix(CompanionAgents.terminalPrefix) { return String(session.dropFirst(CompanionAgents.terminalPrefix.count)) }
        return UUID(uuidString: session) != nil ? "run:" + session : session
    }

    static func visit(_ session: String) { SessionVisits.shared.visit(visitID(session)) }

    /// Finished after you last looked, on the Mac or the phone, and not open on a phone now: "done" (`ready`) on the
    /// phone, as the Mac's list shows it in green until you open it. A settled session is never news.
    func unseen(_ session: String, finished: Date, settled: Bool = false) -> Bool {
        !settled && !watchedSessions.contains(session) && SessionVisits.shared.isUnseen(Self.visitID(session), finished: finished)
    }

    /// Older sessions than the live list holds, a page at a time, or every session that matches the words of `text`
    /// (`CompanionOp.history`). Only the runs of one page become digests, so a long history costs nothing extra.
    func history(_ request: CompanionRequest, deviceID: String, app: AppModel) -> CompanionResponse {
        let workspace = app.workspace
        let fullControl = scopes(of: deviceID).contains(.fullControl)
        let query = CompanionHistory.clean(request.text)
        let runs = workspace.runs.filter { !$0.archived }.sorted { $0.updatedAt > $1.updatedAt }
        let candidates: [WorkspaceRun]
        // Sessions by their ids (a sub-thread or a parent from a session's lineage that the live list leaves out),
        // archived ones too, as the Lineage control opens them: one page, no cursor.
        if let ids = request.items, !ids.isEmpty {
            let wanted = Set(ids.prefix(LineageDigest.limit).compactMap(UUID.init(uuidString:)))
            let now = Date()
            return CompanionResponse(id: request.id, ok: true,
                                     sessions: workspace.runs.filter { wanted.contains($0.id) }.map { digest($0, workspace: workspace, now: now, fullControl: fullControl) })
        }
        if query.isEmpty {
            candidates = Array(runs.dropFirst(CompanionHistory.liveCount))
        } else {
            candidates = runs.filter { run in
                CompanionHistory.matches(query, [run.title, (run.workingDirectory as NSString).lastPathComponent,
                                                 run.branch ?? "", run.provider.displayName])
            }
        }
        let page = CompanionHistory.page(candidates, updated: { $0.updatedAt.timeIntervalSince1970 }, id: { $0.id.uuidString },
                                         after: request.item)
        let now = Date()
        var response = CompanionResponse(id: request.id, ok: true, sessions: page.items.map { digest($0, workspace: workspace, now: now, fullControl: fullControl) })
        response.cursor = page.cursor
        return response
    }

    private func digest(_ run: WorkspaceRun, workspace: WorkspaceManager, now: Date, fullControl: Bool = false) -> SessionDigest {
        var items: [SessionDigest.Item] = []
        for pending in workspace.approvals[run.id] ?? [] {
            let allow = canAllow(pending, fullControl: fullControl)
            var item = SessionDigest.Item(id: pending.id, kind: .approval, title: CompanionPolicy.excerpt(pending.summary),
                                          detail: CompanionPolicy.excerpt(pending.tool), canAllow: allow, options: [])
            // "Always allow" where the agent can remember it, and only for what the phone may allow at all.
            item.canAlways = allow && pending.canAlways ? true : nil
            items.append(item)
        }
        for question in workspace.questions[run.id] ?? [] {
            let first = question.questions.first
            let single = question.questions.count == 1
            let options = single ? (first?.options ?? []) : []
            var item = SessionDigest.Item(id: question.id, kind: .question, title: CompanionPolicy.excerpt(first?.question ?? ""),
                                          detail: CompanionPolicy.excerpt(first?.header ?? ""), canAllow: single,
                                          options: options.map(\.label),
                                          optionPreviews: SessionDigest.Item.previews(options.map { QuestionPreview.display($0.preview) }))
            // Every question with multi-select, for a phone that answers them all (`CompanionFeature.agentsTab`).
            item.questions = Self.questions(question)
            items.append(item)
        }
        // From memory only: the phone asks every few seconds, and reading released timelines back from disk would
        // also keep them all in memory.
        let lastAnswer = workspace.lastAnswer(run.id)
        var digest = SessionDigest(id: run.id.uuidString, title: CompanionPolicy.excerpt(run.title), agent: run.provider.displayName,
                             attention: String(describing: workspace.attention(run, unseen: unseen(run.id.uuidString, finished: run.updatedAt,
                                                                                                         settled: Self.settled(run)),
                                                                               now: now)),
                             folder: (run.workingDirectory as NSString).lastPathComponent, branch: run.branch,
                             updated: run.updatedAt.timeIntervalSince1970, excerpt: CompanionPolicy.excerpt(lastAnswer), items: items,
                             model: (run.resolvedModel ?? run.model).isEmpty ? nil : CompanionPolicy.excerpt(run.resolvedModel ?? run.model),
                             actions: Self.actions(run, now: now, access: workspace.settings.bridgeAccess).map(\.rawValue),
                             canSteer: workspace.canSteer(run.id),
                             limitResetsAt: SnoozePolicy.limitResetEnd(limitedAt: run.limitedAt, resetAt: run.limitResetAt,
                                                                       now: now)?.timeIntervalSince1970,
                             turn: workspace.turnIdentity(run.id),
                             project: InboxProject.key(folder: AgentHub.projectName(run.workingDirectory), path: run.workingDirectory),
                             agentID: run.provider.rawValue,
                             modelChoice: run.autoModel == true ? AutoModel.id : run.model)
        // The Agents tab's menus, shelves, composer choices and queue (`CompanionFeature.agentsTab`).
        digest.actions = (digest.actions ?? []) + Self.tabActions(run, workspace: workspace, fullControl: fullControl).map(\.rawValue)
        Self.addTabFields(&digest, run: run, workspace: workspace, now: now, fullControl: fullControl)
        return digest
    }
}

extension CompanionDiagnosticsLog {
    /// The Mac's companion log (docs/COMPANION.md, "Diagnostics"): local only, copied redacted from Settings › Connections › iPhone.
    static let mac = CompanionDiagnosticsLog(url: NookPaths.supportDirectory.appendingPathComponent("companion-diagnostics.ndjson"))
}

/// One connection from a phone (directly, or through the relay), and what the Mac knows about it once the phone
/// subscribed on it.
@MainActor
final class CompanionPeer {
    let transport: CompanionTransport
    /// A direct connection, counted against `CompanionServer.maxConnections`; the relay limits its own.
    let counted: Bool
    var closed = false
    /// Bytes through the relay that do not make a whole frame yet, and the frames still being answered, in order.
    var reader = CompanionFrameReader()
    var pending = SerialTail()
    /// When the phone last sent anything (a request or a ping).
    var lastHeard = Date()
    /// Set when the phone subscribed: the id every update carries, the phone and its key, and what it was sent.
    var streamID: String?
    var deviceID: String?
    var key: Data?
    var seq = 0
    var sent: [SessionDigest]?
    /// The session the phone has open (`watch`), and its conversation as the phone has it now.
    var watch: String?
    var sentTimeline: [TimelineEntry] = []
    /// The app is in front on the phone, as it last said with `subscribe` or `ping`; nil when it never said.
    var foreground: Bool?
    /// What the phone was sent of the Chats tab and of Nook's conversations over the live connection
    /// (`CompanionFeature.liveChats`), and the chat it has open (`watchChat`) with its messages as the phone has them.
    var sentInbox: [InboxChatDigest]?
    var sentConversations: [ChatDigest]?
    var watchChat: String?
    var sentChatLines: [InboxLine]?
    var sentChatTyping: [InboxTypist]?
    /// Nook's conversation the phone has open (`watchConversation`), and its messages as the phone has them.
    var watchConversation: String?
    var sentMessages: [ChatLine]?
    /// The phone opens compressed answers (`CompanionRequest.compression`), remembered for the connection's lifetime.
    var compression = false
    /// The phone applies incremental session list and timeline append deltas (`CompanionRequest.deltas`).
    var deltas = false
    /// Since when live updates wait for this phone's connection to catch up (`StreamBackpressure`); nil while it keeps up.
    var heldSince: Date?

    init(_ transport: CompanionTransport, counted: Bool) {
        self.transport = transport
        self.counted = counted
    }
}

/// How the Mac answers a phone: a direct TCP connection, or a connection through the relay.
@MainActor
protocol CompanionTransport: AnyObject {
    func send(_ data: Data)
    /// Ends the connection; the server hears of it as for any other close.
    func cancel()
    /// Bytes sent that the network did not take yet: high on a slow or shaky connection, where the live conversation
    /// waits a moment and then goes as one update instead of piling up (`pushConversations`).
    var pending: Int { get }
}

@MainActor
final class TCPTransport: CompanionTransport {
    private let connection: NWConnection
    private(set) var pending = 0

    init(_ connection: NWConnection) { self.connection = connection }

    func send(_ data: Data) {
        let size = data.count
        pending += size
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.pending -= size }
        })
    }

    func cancel() { connection.cancel() }
}

/// Runs work one after another: each piece starts when the previous one finished.
@MainActor
struct SerialTail {
    private var last: Task<Void, Never>?

    func then(_ work: @escaping @MainActor () async -> Void) -> SerialTail {
        let previous = last
        var next = SerialTail()
        next.last = Task { @MainActor in
            await previous?.value
            await work()
        }
        return next
    }
}
