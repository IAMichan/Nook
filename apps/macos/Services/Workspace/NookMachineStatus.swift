import Foundation

// What the live connection to a Nook computer (`NookMachineLinks`) is doing, and how Settings says it. Foundation only,
// so the tests use it as it is.

/// What one machine's connection is doing, as Settings and "Runs on" show it.
struct NookMachineLinkState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// The first attempt since Nook started (or since the machine was added).
        case connecting
        /// Live over this route.
        case connected(CompanionRoute)
        /// A live connection broke and is being made again (the grace): what was known still shows.
        case reconnecting
        /// No route answered; the diagnosis says why, once it ran.
        case offline
    }

    var phase: Phase = .connecting
    /// The sessions on that computer, as it last sent them.
    var sessions: [SessionDigest] = []
    /// Why it cannot be reached (`CompanionDiagnosis`), once checked; nil while connected or not checked yet.
    var diagnosis: CompanionDiagnosis.Result?
    /// When it was last connected.
    var lastConnected: Date?
    /// The next attempt, while offline.
    var nextAttempt: Date?

    var isConnected: Bool { if case .connected = phase { return true } else { return false } }
    var route: CompanionRoute? { if case .connected(let route) = phase { return route } else { return nil } }
}

/// How a computer added with a machine code is doing, from its live connection (`NookMachineLinks`): the status on its
/// row in Settings › Machines, and once opened why it cannot be reached and what to do about it.
enum NookMachineLiveText {
    static func statusText(_ state: NookMachineLinkState) -> String {
        switch state.phase {
        case .connected(let route): return tr("nookMachine.live.connected", routeName(route))
        case .connecting: return tr("nookMachine.live.connecting")
        case .reconnecting: return tr("nookMachine.live.reconnecting")
        case .offline: return tr("nookMachine.live.offline")
        }
    }

    /// What runs there now: how many sessions work, and how many wait for you.
    static func sessions(_ sessions: [SessionDigest]) -> String {
        let working = sessions.filter { $0.attention == "working" }.count
        let waiting = sessions.needingYou
        guard working + waiting > 0 else { return tr("nookMachine.live.noSessions") }
        var parts: [String] = []
        if working > 0 { parts.append(tr("nookMachine.live.working", working)) }
        if waiting > 0 { parts.append(tr("nookMachine.live.needYou", waiting)) }
        return parts.joined(separator: " · ")
    }

    /// How the connection goes: straight on this network, over Tailscale, or through the relay.
    static func routeName(_ route: CompanionRoute) -> String {
        if route.isRelay { return tr("nookMachine.live.route.relay") }
        switch route.kind {
        case .loopback, .lan: return tr("nookMachine.live.route.lan")
        case .tailnet, .vpn: return tr("nookMachine.live.route.tailnet")
        case .internet: return tr("nookMachine.live.route.internet")
        }
    }

    /// Why it cannot be reached, in one sentence about that computer.
    static func headline(_ cause: CompanionDiagnosis.Cause, name: String) -> String {
        switch cause {
        case .connected: return tr("nookMachine.cause.answered", name)
        case .deviceOffline: return tr("nookMachine.cause.deviceOffline")
        case .macTooOld: return tr("nookMachine.cause.tooOld", name)
        case .phoneTooOld: return tr("nookMachine.cause.macTooOld")
        case .clockSkew: return tr("nookMachine.cause.clockSkew", name)
        case .rateLimited: return tr("nookMachine.cause.rateLimited", name)
        case .notPaired: return tr("nookMachine.cause.notPaired", name)
        case .keyMismatch: return tr("nookMachine.cause.keyMismatch", name)
        case .macNotOnRelay: return tr("nookMachine.cause.notOnRelay", name)
        case .relayFull: return tr("nookMachine.cause.relayFull", name)
        case .relayUnreachable: return tr("nookMachine.cause.relayUnreachable")
        case .tailnetSilent: return tr("nookMachine.cause.tailnetSilent", name)
        case .notOnLocalNetwork: return tr("nookMachine.cause.notOnLocalNetwork", name)
        case .macSilent: return tr("nookMachine.cause.silent", name)
        case .notChecked: return tr("nookMachine.cause.notChecked")
        }
    }

    /// What to do about it, about that computer (the shared steps speak of a Mac; here it is a PC with Nook).
    static func step(_ step: CompanionDiagnosis.Step, name: String) -> String? {
        switch step {
        case .connectDevice, .checkInternet: return tr("nookMachine.step.checkInternet")
        case .updateMac: return tr("nookMachine.step.updateThere", name)
        case .updateApp: return tr("nookMachine.step.updateHere")
        case .setClocks: return tr("nookMachine.step.setClocks", name)
        case .waitAMinute: return tr("nookMachine.step.waitAMinute")
        case .pairAgain: return tr("nookMachine.step.pairAgain", name)
        case .wakeMac: return tr("nookMachine.step.wake", name)
        case .openNookOnMac: return tr("nookMachine.step.openNook", name)
        case .checkRelayOnMac: return tr("nookMachine.step.relayThere", name)
        case .keepMacAwake: return tr("nookMachine.step.keepAwake", name)
        case .turnOnTailscale: return tr("nookMachine.step.tailscale", name)
        case .sameWiFi: return tr("nookMachine.step.firewall", name)
        case .setUpAway: return tr("nookMachine.step.setUpAway", name)
        }
    }
}

