import Combine
import Darwin
import Foundation

/// The ports of your machines forwarded to this Mac (`PortForwardPlan`): one `ssh -N -L` per forward, started when you
/// ask for it and stopped with its stop button, when its machine is removed, or when Nook quits. Idle costs nothing: no
/// timer, no polling; an ssh that ends by itself drops out of the list through its termination handler.
@MainActor
final class PortForwardManager: ObservableObject {
    static let shared = PortForwardManager()

    @Published private(set) var forwards: [PortForward] = []
    private var processes: [String: Process] = [:]
    /// Ports already offered in a session's timeline: an address the agent prints again is not offered twice.
    private var offered: [UUID: Set<Int>] = [:]

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    func forwards(on machineID: String) -> [PortForward] {
        forwards.filter { $0.machineID == machineID }
    }

    func forward(on machineID: String, remotePort: Int) -> PortForward? {
        forwards.first { $0.machineID == machineID && $0.remotePort == remotePort }
    }

    /// Forwards `remotePort` of the session's machine to this Mac and returns the forward once its port here answers.
    /// A port forwarded already is returned as it is.
    func start(_ remotePort: Int, target: RemoteTarget, runID: UUID?) async throws -> PortForward {
        if let existing = forward(on: target.machineID, remotePort: remotePort) { return existing }
        let taken = Set(forwards.map(\.localPort))
        guard let local = PortForwardPlan.localPort(for: remotePort, taken: taken, isFree: Self.isFree) else {
            throw Failure(message: tr("forward.noPort", String(remotePort)))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: RemoteLaunch.ssh)
        process.arguments = PortForwardPlan.sshArguments(target: target, localPort: local, remotePort: remotePort,
                                                         password: RemoteLaunch.password(target))
        process.environment = RemoteLaunch.environment(for: target)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        let forward = PortForward(machineID: target.machineID, machineName: target.name, remotePort: remotePort,
                                  localPort: local, runID: runID)
        let key = forward.id
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.ended(key) }
        }
        try process.run()
        processes[key] = process
        // Up to ten seconds for the connection: the forward is there once something listens on the port here.
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard process.isRunning else { break }
            if !Self.isFree(local) {
                forwards.append(forward)
                return forward
            }
        }
        processes[key] = nil
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        // The ssh has ended, so its stderr is closed and reads to its end at once.
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure(message: message.isEmpty ? tr("forward.noAnswer", target.name) : String(message.prefix(300)))
    }

    func stop(_ forward: PortForward) {
        processes.removeValue(forKey: forward.id)?.terminate()
        forwards.removeAll { $0.id == forward.id }
    }

    /// Every forward of a machine (it was removed), or of all machines (Nook quits).
    func stopAll(machineID: String? = nil) {
        for forward in forwards where machineID == nil || forward.machineID == machineID { stop(forward) }
    }

    /// Whether `port` is new for this session's offers, marking it offered.
    func shouldOffer(_ port: Int, runID: UUID) -> Bool {
        offered[runID, default: []].insert(port).inserted
    }

    private func ended(_ key: String) {
        processes[key] = nil
        if forwards.contains(where: { $0.id == key }) { forwards.removeAll { $0.id == key } }
    }

    /// Nothing listens on 127.0.0.1:`port`: a socket can bind it.
    nonisolated static func isFree(_ port: Int) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

extension WorkspaceManager {
    /// The ports a remote session's processes listen on there, in its folder (`RemotePortScan`). One ssh call over the
    /// shared connection; call while somebody looks at the session's browser.
    nonisolated static func remotePorts(_ target: RemoteTarget) async -> [RemotePort] {
        await Task.detached(priority: .utility) {
            guard let output = try? ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.run("sh", ["-c", RemotePortScan.script], target: target, directory: nil),
                                                      environment: RemoteLaunch.environment(for: target), timeout: 20),
                  output.status == 0 else { return [] }
            return RemotePortScan.parse(output.stdout, folder: target.directory)
        }.value
    }

    /// What a signal says in full that could hold an address: an answer, or a command's output.
    nonisolated static func printedText(_ signal: AgentSignal) -> String? {
        switch signal {
        case .text(let text, _): return text
        case .toolFinished(let call): return call.output
        case .toolUpdated(_, _, let output, _, _, _, _): return output
        case .textDelta, .thinkingDelta, .thinking, .thinkingStarted, .thinkingEnded, .composing, .toolStarted, .pause: return nil
        }
    }

    /// A remote session's agent printed a local address: the timeline offers to forward each new port once.
    func offerForwards(_ id: UUID, text: String) {
        guard let run = run(id), run.remote != nil, text.contains("://") else { return }
        let manager = PortForwardManager.shared
        for port in RemotePortScan.ports(inOutput: text) where manager.shouldOffer(port, runID: id) {
            guard let remote = run.remote, manager.forward(on: remote.machineID, remotePort: port) == nil else { continue }
            append(id, RunEvent(kind: .system, text: tr("forward.offer.event", remote.name, String(port)), tool: "forward-offer",
                                callID: id.uuidString, detail: String(port)))
        }
    }
}
