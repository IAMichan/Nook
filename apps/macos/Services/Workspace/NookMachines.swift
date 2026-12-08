import Foundation

// Another computer with Nook (Windows with WSL, or Linux) as a machine for sessions, reached through Nook instead of
// Tailscale, an open port or an ssh config by hand (docs/WORKSPACE-AGENTS.md, "A Nook computer as a machine").
//
// That computer shows a machine code (`nook://machine?…`, `PairingLink.machine`). This Mac pairs with it as a phone
// does, gives it Nook's own SSH key (`MachineDigest`), and from then on every ssh to it goes through a tunnel that
// `MachineTunnels` opens: a companion connection, straight or through the relay, whose first request is `tunnel`.
//
// ssh finds it like any host: Nook keeps `~/.nook/ssh/config` with one block per machine (an alias, its user, Nook's
// key, and `ProxyCommand` to this machine's socket), and puts one `Include` line at the top of `~/.ssh/config`, as
// OrbStack does. So sessions, git, worktrees and Automatic work over the same SSH path as every other machine
// (`RemoteMachines`), and `ssh <alias>` works in a terminal too. Foundation only, so tests can use it independently.

/// A computer paired with its machine code. The pairing key is in the Keychain (`keyAccount`), never here.
struct NookMachine: Codable, Equatable, Identifiable, Sendable {
    /// The pairing's device id (`PairedDevice.identifier(forKey:)`): its socket, its Keychain entry, its relay room.
    var id: String
    /// What the computer calls itself.
    var name: String
    /// The ssh host name Nook gives it (`windows-pc.nook`), in `~/.nook/ssh/config`.
    var alias: String
    /// Who logs in there (in WSL on Windows).
    var user: String
    var host: String
    var port: UInt16
    var alternates: [String] = []
    var relay: String? = nil
    /// Where it said it can be reached since it was paired.
    var endpoints: [CompanionEndpoint] = []

    /// Whether ssh reaches it too (it offered SSH when it was paired). Sessions there never need it.
    var hasSSH: Bool { !user.isEmpty }

    /// This machine after it said where it is now (`hello`): its addresses, and its relay when it named one (an empty
    /// relay means it turned the relay off). Nil fields keep what was known.
    func reporting(endpoints: [CompanionEndpoint]?, relay: String?) -> NookMachine {
        var machine = self
        if let endpoints { machine.endpoints = endpoints }
        if let relay { machine.relay = relay.isEmpty ? nil : relay }
        return machine
    }
}

enum NookMachines {
    static let defaultsKey = "agents.nookMachines"
    static let aliasSuffix = ".nook"

    static func load(defaults: UserDefaults = .standard) -> [NookMachine] {
        guard let data = defaults.data(forKey: defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([NookMachine].self, from: data)) ?? []
    }

    static func save(_ machines: [NookMachine], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(machines) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    /// The Keychain account of a machine's pairing key (base64url).
    static func keyAccount(_ id: String) -> String { "machine.pairing." + id }

    /// The folder Nook keeps its SSH parts in: its key, its config, the machines' host keys and their sockets.
    static func directory(home: String = NSHomeDirectory()) -> String { (home as NSString).appendingPathComponent(".nook/ssh") }

    static func socketPath(_ id: String, home: String = NSHomeDirectory()) -> String {
        (directory(home: home) as NSString).appendingPathComponent(id + ".sock")
    }

    static func keyPath(home: String = NSHomeDirectory()) -> String {
        (directory(home: home) as NSString).appendingPathComponent("id_ed25519")
    }

    /// An ssh host name from what the computer calls itself: lowercase letters, digits and dashes, then `.nook`; another
    /// number when one is taken ("windows-pc.nook", "windows-pc-2.nook").
    static func alias(for name: String, taken: Set<String>) -> String {
        var base = ""
        for scalar in name.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                base.unicodeScalars.append(scalar)
            } else if !base.isEmpty, !base.hasSuffix("-") {
                base += "-"
            }
        }
        while base.hasSuffix("-") { base.removeLast() }
        if base.isEmpty { base = "computer" }
        base = String(base.prefix(40))
        var candidate = base + aliasSuffix
        var number = 2
        while taken.contains(candidate) {
            candidate = "\(base)-\(number)" + aliasSuffix
            number += 1
        }
        return candidate
    }

    /// How long what a machine said about itself counts before a tunnel to it asks again. A relay turned on (or a new
    /// address) there is picked up the next time you use it at home, without restarting Nook here.
    static let refreshInterval: TimeInterval = 10 * 60

    /// Whether a tunnel that just opened should ask the machine where it is now.
    static func shouldRefresh(lastAsked: Date?, now: Date) -> Bool {
        guard let lastAsked else { return true }
        return now.timeIntervalSince(lastAsked) >= refreshInterval || now < lastAsked
    }

    /// Every way to it: the code's address and alternates, what it reported since, and the relay last.
    static func routes(_ machine: NookMachine) -> [CompanionRoute] {
        var routes: [CompanionRoute] = []
        func add(_ route: CompanionRoute) { if !routes.contains(route) { routes.append(route) } }
        add(CompanionRoute(host: machine.host, port: machine.port))
        for alternate in machine.alternates { add(CompanionRoute(host: alternate, port: machine.port)) }
        for endpoint in machine.endpoints { add(CompanionRoute(host: endpoint.host, port: endpoint.port, learned: true, tailnet: endpoint.tailnet ?? false)) }
        if let relay = machine.relay { add(.viaRelay(relay)) }
        return routes
    }

    /// `~/.nook/ssh/config`: one block per machine. The host key of each is its own (`known_hosts` in the same folder),
    /// trusted on first use: the tunnel itself is already sealed with the pairing key, so nothing else can answer.
    static func sshConfig(_ machines: [NookMachine], home: String = NSHomeDirectory()) -> String {
        var text = "# Written by Nook (Settings › Machines › Add a Nook computer). Changes here are overwritten.\n"
        let folder = directory(home: home)
        for machine in machines.filter(\.hasSSH).sorted(by: { $0.alias < $1.alias }) {
            text += """

            Host \(machine.alias)
              HostName \(machine.alias)
              User \(machine.user)
              IdentityFile "\(keyPath(home: home))"
              IdentitiesOnly yes
              ProxyCommand /usr/bin/nc -U "\(socketPath(machine.id, home: home))"
              UserKnownHostsFile "\((folder as NSString).appendingPathComponent("known_hosts"))"
              StrictHostKeyChecking accept-new
              ServerAliveInterval 30

            """
        }
        return text
    }

    /// The line that makes ssh read Nook's config.
    static func includeLine(home: String = NSHomeDirectory()) -> String {
        "Include \"" + (directory(home: home) as NSString).appendingPathComponent("config") + "\""
    }

    /// `~/.ssh/config` with Nook's `Include` at the top (where ssh reads it for every host), or nil when it is there
    /// already. Everything else stays exactly as it was.
    static func withInclude(_ userConfig: String?, home: String = NSHomeDirectory()) -> String? {
        let line = includeLine(home: home)
        let existing = userConfig ?? ""
        if existing.split(separator: "\n", omittingEmptySubsequences: false).contains(where: { $0.trimmingCharacters(in: .whitespaces) == line }) {
            return nil
        }
        return "# Added by Nook: the computers you added with a machine code.\n" + line + "\n\n" + existing
    }

    /// An SSH user name as ssh takes it in a config file.
    static func isValidUser(_ user: String) -> Bool {
        !user.isEmpty && user.count <= 64 && user.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
            && !user.hasPrefix("-")
    }
}
