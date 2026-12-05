import Foundation

// Dev servers of sessions on another machine, forwarded to this Mac (`ssh -L`) so Nook's browser can open them. A
// session there runs its server on that machine's localhost, out of reach here: Nook finds the ports it listens on
// (`RemotePortScan`, one ssh call while the browser shows the session) and the addresses the agent prints
// (`RemotePortScan.ports(inOutput:)`), offers to forward one, and keeps a list of what is forwarded per machine, each with
// a stop button. Foundation only and pure; `PortForwardManager` runs the ssh processes.

/// A port a process listens on, on the session's machine.
struct RemotePort: Equatable, Identifiable, Sendable {
    var port: Int
    /// The process's short name ("node"), when the machine says.
    var command: String = ""
    var id: Int { port }
}

enum RemotePortScan {
    /// The listening TCP sockets of the machine with each process's folder: `ss` on Linux (with `/proc/<pid>/cwd`, only
    /// readable for your own processes), else `lsof` (a Mac, a BSD). Each part under a `@@` marker for `parse`.
    static let script = """
    if command -v ss >/dev/null 2>&1; then
      echo '@@ss'; ss -Htlnp 2>/dev/null
      echo '@@cwd'; for p in $(ss -Htlnp 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do printf '%s %s\\n' "$p" "$(readlink "/proc/$p/cwd" 2>/dev/null)"; done
    elif command -v lsof >/dev/null 2>&1; then
      echo '@@lsof'; lsof -nP -iTCP -sTCP:LISTEN -F pcn 2>/dev/null
      pids=$(lsof -nP -iTCP -sTCP:LISTEN -t 2>/dev/null | sort -u | paste -sd, -)
      echo '@@lsofcwd'; if [ -n "$pids" ]; then lsof -a -d cwd -p "$pids" -F pn 2>/dev/null; fi
    fi
    exit 0
    """

    /// The ports in the output of `script` whose process works in `folder` (or below it), one per port, sorted. Ports
    /// that are never a page (databases, debuggers: `DevServerScanner.skippedPorts`) are left out.
    static func parse(_ output: String, folder: String) -> [RemotePort] {
        var section = ""
        var listeners: [(port: Int, pid: Int32?, command: String)] = []
        var folders: [Int32: String] = [:]
        var lsofPID: Int32?
        var lsofCommand = ""
        var lsofCwdPID: Int32?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("@@") {
                section = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            switch section {
            case "ss":
                if let listener = ssLine(line) { listeners.append(listener) }
            case "cwd":
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.count == 2, let pid = Int32(parts[0]), !parts[1].isEmpty { folders[pid] = parts[1] }
            case "lsof":
                guard let tag = line.first else { continue }
                let value = String(line.dropFirst())
                switch tag {
                case "p": lsofPID = Int32(value); lsofCommand = ""
                case "c": lsofCommand = value
                case "n": if let port = port(ofAddress: value) { listeners.append((port, lsofPID, lsofCommand)) }
                default: continue
                }
            case "lsofcwd":
                guard let tag = line.first else { continue }
                let value = String(line.dropFirst())
                if tag == "p" { lsofCwdPID = Int32(value) } else if tag == "n", let pid = lsofCwdPID { folders[pid] = value }
            default:
                continue
            }
        }
        let root = trimmed(folder)
        var found: [Int: RemotePort] = [:]
        for listener in listeners where !DevServerScanner.skippedPorts.contains(listener.port) && found[listener.port] == nil {
            guard let pid = listener.pid, let cwd = folders[pid].map(trimmed), !root.isEmpty,
                  cwd == root || cwd.hasPrefix(root + "/") else { continue }
            found[listener.port] = RemotePort(port: listener.port, command: listener.command)
        }
        return found.values.sorted { $0.port < $1.port }
    }

    /// One line of `ss -Htlnp`: `LISTEN 0 511 0.0.0.0:3000 0.0.0.0:* users:(("node",pid=12,fd=20))`.
    static func ssLine(_ line: String) -> (port: Int, pid: Int32?, command: String)? {
        let columns = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard columns.count >= 4, let port = port(ofAddress: columns[3]) else { return nil }
        var pid: Int32?
        var command = ""
        if let users = line.range(of: "users:((") {
            let rest = line[users.upperBound...]
            if rest.first == "\"", let close = rest.dropFirst().firstIndex(of: "\"") {
                command = String(rest[rest.index(after: rest.startIndex)..<close])
            }
            if let marker = rest.range(of: "pid=") {
                pid = Int32(rest[marker.upperBound...].prefix { $0.isNumber })
            }
        }
        return (port, pid, command)
    }

    /// The port of `127.0.0.1:3000`, `[::]:5173`, `*:8080`; nil for anything else.
    static func port(ofAddress address: String) -> Int? {
        guard let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]),
              (1...65_535).contains(port) else { return nil }
        return port
    }

    /// The ports of local addresses an agent printed (`http://localhost:3000`, `http://127.0.0.1:5173/`, `0.0.0.0`,
    /// `[::1]`), each once, in the order they first appear. On another machine those are that machine's ports.
    static func ports(inOutput text: String) -> [Int] {
        guard text.contains("://") else { return [] }
        var found: [Int] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in urlPattern?.matches(in: text, range: range) ?? [] {
            guard let portRange = Range(match.range(at: 1), in: text), let port = Int(text[portRange]),
                  (1...65_535).contains(port), !DevServerScanner.skippedPorts.contains(port), !found.contains(port) else { continue }
            found.append(port)
        }
        return found
    }

    private static let urlPattern = try? NSRegularExpression(
        pattern: #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d{2,5})(?![0-9])"#, options: [.caseInsensitive])

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// A port of a machine reachable on this Mac: `localhost:<localPort>` here is `localhost:<remotePort>` there.
struct PortForward: Equatable, Identifiable, Sendable {
    var machineID: String
    var machineName: String
    var remotePort: Int
    var localPort: Int
    /// The session it was forwarded for, when it was one.
    var runID: UUID?
    var id: String { machineID + ":" + String(remotePort) }
    var url: URL { URL(string: "http://localhost:\(localPort)")! }
}

enum PortForwardPlan {
    /// `ssh -N -L 127.0.0.1:<local>:localhost:<remote> … host`: a connection of its own that only forwards, ends when
    /// Nook stops it, and fails at once when the port here cannot be bound (`ExitOnForwardFailure`). Only this Mac can
    /// reach the forwarded port (bound to 127.0.0.1).
    static func sshArguments(target: RemoteTarget, localPort: Int, remotePort: Int, password: String?) -> [String] {
        var arguments = ["-N", "-T"] + RemoteLaunch.authentication(password: password)
        arguments += ["-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30",
                      "-o", "ServerAliveCountMax=3", "-L", "127.0.0.1:\(localPort):localhost:\(remotePort)"]
        arguments += RemoteLaunch.destination(port: target.port, identityFile: target.identityFile)
        return arguments + ["--", target.host]
    }

    /// The port here for a forward of `remote`: the same number when it is free, else the next free one above it
    /// (at most `span` further). Ports another forward holds count as taken.
    static func localPort(for remote: Int, taken: Set<Int>, span: Int = 50, isFree: (Int) -> Bool) -> Int? {
        let start = max(1024, remote)
        for port in start...min(65_535, start + span) where !taken.contains(port) && isFree(port) {
            return port
        }
        return nil
    }

    /// The forwards of each machine, in the order the machines are listed, each machine's sorted by its port there.
    static func grouped(_ forwards: [PortForward], machineOrder: [String]) -> [(machineID: String, forwards: [PortForward])] {
        let byMachine = Dictionary(grouping: forwards, by: \.machineID)
        let order = machineOrder.filter { byMachine[$0] != nil } + byMachine.keys.filter { !machineOrder.contains($0) }.sorted()
        return order.map { ($0, (byMachine[$0] ?? []).sorted { $0.remotePort < $1.remotePort }) }
    }
}
