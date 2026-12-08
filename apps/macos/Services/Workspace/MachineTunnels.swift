import Foundation
import Network
import Darwin

/// Computers paired with a machine code, reached through Nook (see `NookMachines`): pairing, Nook's SSH key, the ssh
/// config, and one socket per machine that ssh's `ProxyCommand` (`nc -U`) connects to. Every connection to that socket
/// becomes a tunnel: a companion connection to the computer, straight or through the relay, whose first request is
/// `tunnel`; after its answer the bytes are SSH's own, passed through both ways.
final class MachineTunnels: @unchecked Sendable {
    static let shared = MachineTunnels()

    enum Failure: Error, Equatable {
        /// Not a machine code (a phone's code, or no code at all).
        case notMachineCode
        /// None of its addresses, nor the relay, answered.
        case unreachable
        /// It answered, but said no; the code of what is missing (`MachineDigest.Missing`) or its own words.
        case refused(String?)
        /// Nook's SSH key or its files could not be made here.
        case local(String)

        var text: String {
            switch self {
            case .notMachineCode: return tr("nookMachine.error.notCode")
            case .unreachable: return tr("nookMachine.error.unreachable")
            case .refused(let message): return MachineTunnels.missingText(message)
            case .local(let why): return why
            }
        }
    }

    private let lock = NSLock()
    private var listeners: [String: Int32] = [:]
    private var sources: [String: DispatchSourceRead] = [:]
    /// The route that worked last, per machine, tried first next time.
    private var lastRoute: [String: CompanionRoute] = [:]
    /// When each machine was last asked where it is (`refresh`), so tunnels ask again at most every
    /// `NookMachines.refreshInterval`.
    private var lastAsked: [String: Date] = [:]
    private let acceptQueue = DispatchQueue(label: "nl.imdigital.nook.machines.accept")

    // MARK: Lifecycle

    /// At launch: the config written again and a socket for every machine, and what each reports about itself now.
    /// After that, a tunnel that opens asks again now and then (`refreshIfDue`), so a relay turned on there later is
    /// known without restarting Nook.
    func start() {
        let machines = NookMachines.load()
        guard !machines.isEmpty else { return }
        try? writeConfig(machines)
        for machine in machines { startListening(machine) }
        Task.detached(priority: .utility) {
            for machine in machines {
                self.markAsked(machine.id)
                await self.refresh(machine)
            }
        }
    }

    /// Pairs with a machine code and adds the computer as a machine: Nook's SSH key goes along, ssh learns its alias.
    func pair(code: String) async -> Result<RemoteMachine, Failure> {
        guard let link = PairingLink.parse(code), link.machine else { return .failure(.notMachineCode) }
        let publicKey: String
        switch Self.ensureKey() {
        case .success(let key): publicKey = key
        case .failure(let failure): return .failure(failure)
        }
        let routes = NookMachines.routes(NookMachine(id: "", name: link.macName, alias: "", user: "", host: link.host, port: link.port,
                                                    alternates: link.alternates, relay: link.relay))
        let hello = CompanionRequest(op: .hello, text: MachineName.local)
        guard case .success(let (said, route)) = await Self.request(hello, key: link.key, routes: routes) else { return .failure(.unreachable) }
        guard said.ok else { return .failure(.refused(said.message)) }
        // Sessions run in Nook there and are driven over this connection (`NookMachineLinks`), as t3code drives its
        // server, so pairing needs nothing else. When that computer also offers SSH (WSL with its SSH server), ssh,
        // git and a terminal can reach it too; without it the pairing still holds.
        let ask = CompanionRequest(op: .machine, text: publicKey)
        var sshUser = ""
        if case .success(let (answer, _)) = await Self.request(ask, key: link.key, routes: [route]), answer.ok,
           let digest = answer.machine, digest.ready, NookMachines.isValidUser(digest.user) {
            sshUser = digest.user
        }

        let id = PairedDevice.identifier(forKey: link.key)
        guard SecretStore.write(Base64URL.encode(link.key), account: NookMachines.keyAccount(id)) == errSecSuccess else {
            return .failure(.local(tr("nookMachine.error.keychain")))
        }
        var machines = NookMachines.load().filter { $0.id != id }
        let taken = Set(machines.map(\.alias)).union(RemoteMachines.load().map(\.host))
        let machine = NookMachine(id: id, name: said.macName ?? link.macName, alias: NookMachines.alias(for: said.macName ?? link.macName, taken: taken),
                                  user: sshUser, host: link.host, port: link.port, alternates: link.alternates,
                                  relay: said.relay.flatMap { $0.isEmpty ? nil : $0 } ?? link.relay, endpoints: said.endpoints ?? [])
        machines.append(machine)
        NookMachines.save(machines)
        remember(route, for: id)
        markAsked(id)
        do { try writeConfig(machines) } catch { return .failure(.local(error.localizedDescription)) }
        startListening(machine)
        Task { @MainActor in NookMachineLinks.shared.sync() }
        return .success(RemoteMachine(name: machine.name, host: machine.alias, nookMachine: id))
    }

    /// Forgets a machine: its key, its socket and its block in the ssh config. The computer keeps its pairing until
    /// you remove this Mac there.
    func forget(_ id: String) {
        stopListening(id)
        SecretStore.remove(NookMachines.keyAccount(id))
        let machines = NookMachines.load().filter { $0.id != id }
        NookMachines.save(machines)
        try? writeConfig(machines)
        Task { @MainActor in NookMachineLinks.shared.sync() }
    }

    /// Asks the computer where it is now (its addresses and relay), for the next tunnels.
    private func refresh(_ machine: NookMachine) async {
        guard let key = key(machine.id) else { return }
        let hello = CompanionRequest(op: .hello, text: MachineName.local)
        guard case .success(let (said, route)) = await Self.request(hello, key: key, routes: routes(machine)), said.ok else { return }
        remember(route, for: machine.id)
        var machines = NookMachines.load()
        guard let index = machines.firstIndex(where: { $0.id == machine.id }) else { return }
        let updated = machines[index].reporting(endpoints: said.endpoints, relay: said.relay)
        guard updated != machines[index] else { return }
        if updated.relay != machines[index].relay {
            Log.agents.notice("Nook machine \(machine.alias, privacy: .public): relay \(updated.relay == nil ? "off" : "on", privacy: .public)")
        }
        machines[index] = updated
        NookMachines.save(machines)
    }

    /// Asks the machine where it is now when that was last asked more than `NookMachines.refreshInterval` ago.
    private func refreshIfDue(_ id: String) {
        let now = Date()
        lock.lock()
        let due = NookMachines.shouldRefresh(lastAsked: lastAsked[id], now: now)
        if due { lastAsked[id] = now }
        lock.unlock()
        guard due, let machine = NookMachines.load().first(where: { $0.id == id }) else { return }
        Task.detached(priority: .utility) { await self.refresh(machine) }
    }

    private func markAsked(_ id: String) {
        lock.lock(); lastAsked[id] = Date(); lock.unlock()
    }

    func remember(_ route: CompanionRoute, for id: String) {
        lock.lock(); lastRoute[id] = route; lock.unlock()
    }

    func key(_ id: String) -> Data? {
        SecretStore.read(NookMachines.keyAccount(id)).flatMap(Base64URL.decode)
    }

    /// The route that worked last first.
    func routes(_ machine: NookMachine) -> [CompanionRoute] {
        var routes = NookMachines.routes(machine)
        lock.lock(); let last = lastRoute[machine.id]; lock.unlock()
        if let last, let index = routes.firstIndex(of: last) { routes.insert(routes.remove(at: index), at: 0) }
        return routes
    }

    // MARK: Files

    /// Nook's own SSH key (made once, without a passphrase, readable only by you); its public line.
    static func ensureKey() -> Result<String, Failure> {
        let path = NookMachines.keyPath()
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: NookMachines.directory(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(.local(error.localizedDescription))
        }
        if !fm.fileExists(atPath: path) {
            let made = try? ProcessRunner.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "nook@" + MachineName.local, "-f", path], timeout: 20)
            guard made?.status == 0 else { return .failure(.local(tr("nookMachine.error.key"))) }
        }
        guard let line = try? String(contentsOfFile: path + ".pub", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !line.isEmpty else { return .failure(.local(tr("nookMachine.error.key"))) }
        return .success(line)
    }

    /// `~/.nook/ssh/config`, and the `Include` for it at the top of `~/.ssh/config`.
    private func writeConfig(_ machines: [NookMachine]) throws {
        let folder = NookMachines.directory()
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try NookMachines.sshConfig(machines).write(toFile: (folder as NSString).appendingPathComponent("config"), atomically: true, encoding: .utf8)
        let sshFolder = (NSHomeDirectory() as NSString).appendingPathComponent(".ssh")
        let userConfig = (sshFolder as NSString).appendingPathComponent("config")
        let existing = try? String(contentsOfFile: userConfig, encoding: .utf8)
        guard let updated = NookMachines.withInclude(existing) else { return }
        try FileManager.default.createDirectory(atPath: sshFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let existing {
            // The old one stays next to it, once, in case something reads it differently now.
            let backup = userConfig + ".before-nook"
            if !FileManager.default.fileExists(atPath: backup) { try? existing.write(toFile: backup, atomically: true, encoding: .utf8) }
        }
        try updated.write(toFile: userConfig, atomically: true, encoding: .utf8)
        chmod(userConfig, 0o600)
    }

    // MARK: Sockets

    private func startListening(_ machine: NookMachine) {
        stopListening(machine.id)
        let path = NookMachines.socketPath(machine.id)
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = UInt8(bitPattern: byte) }
        }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else { close(fd); return }
        chmod(path, 0o600)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        let id = machine.id
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // Only you: the socket is 0600, and the peer must be this user.
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); return }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            self?.serve(client, machineID: id)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        lock.lock(); sources[machine.id] = source; listeners[machine.id] = fd; lock.unlock()
    }

    private func stopListening(_ id: String) {
        lock.lock()
        let source = sources.removeValue(forKey: id)
        listeners[id] = nil
        lock.unlock()
        source?.cancel()
        unlink(NookMachines.socketPath(id))
    }

    /// One ssh connection: a tunnel opened, then bytes both ways until either side ends.
    private func serve(_ client: Int32, machineID: String) {
        Task.detached(priority: .userInitiated) { [self] in
            guard let machine = NookMachines.load().first(where: { $0.id == machineID }), let key = key(machineID) else {
                close(client)
                return
            }
            switch await Self.openTunnel(key: key, routes: routes(machine)) {
            case .success(let (link, rest, route)):
                remember(route, for: machineID)
                refreshIfDue(machineID)
                TunnelPump(fd: client, link: link).run(first: rest)
            case .failure(let failure):
                Log.agents.notice("Nook machine \(machine.alias, privacy: .public): no tunnel (\(String(describing: failure), privacy: .public))")
                close(client)
            }
        }
    }

    // MARK: Requests

    /// A request with this pairing over the first route that answers, and the route that did.
    static func request(_ request: CompanionRequest, key: Data, routes: [CompanionRoute]) async -> Result<(CompanionResponse, CompanionRoute), Failure> {
        guard let framed = frame(request, key: key) else { return .failure(.local("seal")) }
        for route in routes {
            guard let link = MachineLink(route: route, key: key) else { continue }
            defer { link.cancel() }
            guard await link.open(timeout: route.isRelay ? 10 : 3), await link.send(framed) else { continue }
            if let (response, _) = await answer(on: link, key: key, id: request.id, timeout: 20) {
                return .success((response, route))
            }
        }
        return .failure(.unreachable)
    }

    /// A tunnel over the first route that takes one: the connection, the bytes that came after the answer (the SSH
    /// server speaks first), and the route.
    static func openTunnel(key: Data, routes: [CompanionRoute]) async -> Result<(MachineLink, Data, CompanionRoute), Failure> {
        var last = Failure.unreachable
        for route in routes {
            let request = CompanionRequest(op: .tunnel)
            guard let framed = frame(request, key: key), let link = MachineLink(route: route, key: key) else { continue }
            guard await link.open(timeout: route.isRelay ? 10 : 3), await link.send(framed),
                  let (response, rest) = await answer(on: link, key: key, id: request.id, timeout: 40) else {
                link.cancel()
                continue
            }
            guard response.ok else {
                link.cancel()
                last = .refused(response.message)
                continue
            }
            return .success((link, rest, route))
        }
        return .failure(last)
    }

    static func frame(_ request: CompanionRequest, key: Data) -> Data? {
        guard let json = try? JSONEncoder().encode(request),
              let sealed = try? CompanionSeal.seal(json, pairingKey: key, deviceID: PairedDevice.identifier(forKey: key), direction: .request) else { return nil }
        return CompanionFrameReader.frame(sealed)
    }

    /// The answer to `id`, and whatever came after it on the connection.
    private static func answer(on link: MachineLink, key: Data, id: String, timeout: TimeInterval) async -> (CompanionResponse, Data)? {
        await withTaskGroup(of: (CompanionResponse, Data)?.self) { group in
            group.addTask {
                var reader = CompanionFrameReader()
                while let data = await link.receive() {
                    if let frame = reader.firstFrame(data) {
                        guard let plain = try? CompanionSeal.open(frame, pairingKey: key, direction: .response),
                              let response = try? CompanionWire.decode(CompanionResponse.self, from: plain), response.id == id else { return nil }
                        return (response, reader.takeRest())
                    }
                    if reader.overflowed { return nil }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil { link.cancel() }
            return first
        }
    }

    /// What is missing, in words (`MachineDigest.Missing`); anything else as the computer said it.
    static func missingText(_ message: String?) -> String {
        switch message.flatMap(MachineDigest.Missing.init(rawValue:)) {
        case .wsl?: return tr("nookMachine.missing.wsl")
        case .linuxUser?: return tr("nookMachine.missing.linuxUser")
        case .sshInWsl?: return tr("nookMachine.missing.sshInWsl")
        case .sshServer?: return tr("nookMachine.missing.sshServer")
        case nil:
            if message == "unsupported" { return tr("nookMachine.error.unsupported") }
            return message.flatMap { $0.isEmpty ? nil : $0 } ?? tr("nookMachine.error.refused")
        }
    }
}

/// One connection over a route: TCP straight to the computer, or a WebSocket to its room on the relay (as the iPhone's
/// `RouteLink` opens them).
final class MachineLink: @unchecked Sendable {
    let connection: NWConnection
    let webSocket: Bool
    let queue = DispatchQueue(label: "nl.imdigital.nook.machines.link")

    init?(route: CompanionRoute, key: Data) {
        if let relay = route.relay {
            guard let url = CompanionRelay.socketURL(relay: relay, room: CompanionRelay.room(forKey: key), role: .phone) else { return nil }
            let parameters: NWParameters = url.scheme == "wss" ? .tls : .tcp
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            options.maximumMessageSize = 1024 * 1024
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
            connection = NWConnection(to: .url(url), using: parameters)
            webSocket = true
        } else {
            guard let port = NWEndpoint.Port(rawValue: route.port) else { return nil }
            connection = NWConnection(host: NWEndpoint.Host(route.host), port: port, using: .tcp)
            webSocket = false
        }
    }

    /// Whether it opened within `timeout`.
    func open(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(true)
                case .failed, .waiting, .cancelled: once.resume(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.resume(false) }
        }
    }

    func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            send(data) { continuation.resume(returning: $0) }
        }
    }

    func send(_ data: Data, completion: @escaping @Sendable (Bool) -> Void) {
        if webSocket {
            let context = NWConnection.ContentContext(identifier: "data", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { completion($0 == nil) })
        } else {
            connection.send(content: data, completion: .contentProcessed { completion($0 == nil) })
        }
    }

    /// The next bytes; nil once the connection ended.
    func receive() async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            receive { continuation.resume(returning: $0) }
        }
    }

    func receive(_ handler: @escaping @Sendable (Data?) -> Void) {
        if webSocket {
            connection.receiveMessage { [weak self] data, context, _, error in
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                switch metadata?.opcode {
                case .binary?, .cont?:
                    if let data, !data.isEmpty { handler(data) } else if error != nil { handler(nil) } else { self?.receive(handler) }
                case .close?: handler(nil)
                default:
                    // A pong or a text keep-alive: not the tunnel's.
                    if error != nil { handler(nil) } else { self?.receive(handler) }
                }
            }
        } else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                if let data, !data.isEmpty { handler(data) } else if complete || error != nil { handler(nil) } else { handler(Data()) }
            }
        }
    }

    func cancel() { connection.cancel() }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func resume(_ value: Bool) {
            lock.lock(); let c = continuation; continuation = nil; lock.unlock()
            c?.resume(returning: value)
        }
    }
}

/// Bytes between ssh's socket and the tunnel, both ways, until either side ends; then both close.
final class TunnelPump: @unchecked Sendable {
    private let fd: Int32
    private let link: MachineLink
    private let lock = NSLock()
    private var open = 2

    init(fd: Int32, link: MachineLink) {
        self.fd = fd
        self.link = link
    }

    func run(first: Data) {
        guard first.isEmpty || write(first) else {
            link.cancel()
            close(fd)
            return
        }
        // Tunnel to ssh: on the link's queue, as it comes.
        downstream()
        // ssh to the tunnel: a thread of its own blocks on the socket, one chunk in flight at a time.
        let thread = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                let sent = DispatchSemaphore(value: 0)
                let ok = OKBox()
                link.send(Data(buffer[0..<n])) { ok.value = $0; sent.signal() }
                sent.wait()
                if !ok.value { break }
            }
            finish()
        }
        thread.name = "nook-machine-tunnel"
        thread.start()
    }

    private func downstream() {
        link.receive { [self] data in
            guard let data else { return finish() }
            if !data.isEmpty, !write(data) { return finish() }
            downstream()
        }
    }

    private func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written <= 0 {
                    if written < 0, errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// Ends the tunnel: the link cancelled, the socket shut so the reading thread wakes, closed once both sides are done.
    private func finish() {
        lock.lock()
        open -= 1
        let last = open <= 0
        lock.unlock()
        link.cancel()
        shutdown(fd, SHUT_RDWR)
        if last { close(fd) }
    }

    private final class OKBox: @unchecked Sendable { var value = false }
}
