import XCTest

/// A computer with Nook as a machine, added with its machine code (`NookMachines`, `PairingLink.machine`): the code, the
/// alias, the ssh config Nook keeps, and the frame that turns a connection into a tunnel.
final class NookMachinesTests: XCTestCase {
    private let key = Data(repeating: 7, count: PairingLink.keyLength)

    func testAMachineCodeIsItsOwnKind() throws {
        let code = PairingLink(host: "pc.local", port: 5000, key: key, macName: "Windows-pc", alternates: ["100.101.1.2"],
                               relay: "https://relay.example.com", machine: true)
        let url = try XCTUnwrap(code.url?.absoluteString)
        XCTAssertTrue(url.hasPrefix("nook://machine?"), url)
        let parsed = try XCTUnwrap(PairingLink.parse(url))
        XCTAssertTrue(parsed.machine)
        XCTAssertEqual(parsed, code)
        // A phone's code stays a phone's.
        let phone = try XCTUnwrap(PairingLink(host: "pc.local", port: 5000, key: key, macName: "Mac").url?.absoluteString)
        XCTAssertEqual(PairingLink.parse(phone)?.machine, false)
        XCTAssertTrue(phone.hasPrefix("nook://pair?"))
    }

    func testAliasesAreSshNamesAndNeverTaken() {
        XCTAssertEqual(NookMachines.alias(for: "Windows-PC", taken: []), "windows-pc.nook")
        XCTAssertEqual(NookMachines.alias(for: "Michan’s Desktop (thuis)", taken: []), "michan-s-desktop-thuis.nook")
        XCTAssertEqual(NookMachines.alias(for: "Windows-PC", taken: ["windows-pc.nook"]), "windows-pc-2.nook")
        XCTAssertEqual(NookMachines.alias(for: "💻", taken: []), "computer.nook")
        XCTAssertTrue(RemoteMachines.isValidHost(NookMachines.alias(for: "Studio PC", taken: [])))
    }

    func testTheConfigProxiesThroughNooksSocket() {
        let machine = NookMachine(id: "0123456789abcdef", name: "Windows-pc", alias: "windows-pc.nook", user: "micha",
                                  host: "pc.local", port: 5000)
        let config = NookMachines.sshConfig([machine], home: "/Users/me")
        XCTAssertTrue(config.contains("Host windows-pc.nook\n"))
        XCTAssertTrue(config.contains("  User micha\n"))
        XCTAssertTrue(config.contains(#"  ProxyCommand /usr/bin/nc -U "/Users/me/.nook/ssh/0123456789abcdef.sock""#))
        XCTAssertTrue(config.contains(#"  IdentityFile "/Users/me/.nook/ssh/id_ed25519""#))
        XCTAssertTrue(config.contains(#"  UserKnownHostsFile "/Users/me/.nook/ssh/known_hosts""#))
        XCTAssertTrue(config.contains("  StrictHostKeyChecking accept-new\n"))
        XCTAssertEqual(NookMachines.socketPath("0123456789abcdef", home: "/Users/me").utf8.count < 104, true, "fits a unix socket path")
    }

    /// Paired without SSH (sessions run in Nook there, driven over the live connection): no ssh block for it.
    func testAMachineWithoutSSHGetsNoSSHBlock() {
        let withSSH = NookMachine(id: "a", name: "Box", alias: "box.nook", user: "me", host: "box.local", port: 5000)
        let without = NookMachine(id: "b", name: "Laptop", alias: "laptop.nook", user: "", host: "laptop.local", port: 5000)
        XCTAssertTrue(withSSH.hasSSH)
        XCTAssertFalse(without.hasSSH)
        let config = NookMachines.sshConfig([withSSH, without], home: "/Users/me")
        XCTAssertTrue(config.contains("Host box.nook\n"))
        XCTAssertFalse(config.contains("laptop.nook"))
    }

    func testTheIncludeGoesOnTopOnce() throws {
        let line = NookMachines.includeLine(home: "/Users/me")
        XCTAssertEqual(line, #"Include "/Users/me/.nook/ssh/config""#)
        let fresh = try XCTUnwrap(NookMachines.withInclude(nil, home: "/Users/me"))
        XCTAssertTrue(fresh.contains(line))
        let mine = "Host buildbox\n  User me\n"
        let updated = try XCTUnwrap(NookMachines.withInclude(mine, home: "/Users/me"))
        XCTAssertLessThan(try XCTUnwrap(updated.range(of: line)).lowerBound, try XCTUnwrap(updated.range(of: "Host buildbox")).lowerBound,
                          "before every Host block, so ssh reads it for every host")
        XCTAssertTrue(updated.hasSuffix(mine), "the rest stays as it was")
        XCTAssertNil(NookMachines.withInclude(updated, home: "/Users/me"), "once")
    }

    func testRoutesGoStraightFirstAndThroughTheRelayLast() {
        let machine = NookMachine(id: "x", name: "pc", alias: "pc.nook", user: "me", host: "pc.local", port: 5000,
                                  alternates: ["192.168.1.20"], relay: "https://relay.example.com",
                                  endpoints: [CompanionEndpoint(host: "100.101.1.2", port: 5000, tailnet: true),
                                              CompanionEndpoint(host: "192.168.1.20", port: 5000, tailnet: nil)])
        let routes = NookMachines.routes(machine)
        XCTAssertEqual(routes.map(\.host), ["pc.local", "192.168.1.20", "100.101.1.2", "192.168.1.20", "relay.example.com"])
        XCTAssertEqual(routes.last?.relay, "https://relay.example.com")
        XCTAssertTrue(routes[2].tailnet)
    }

    func testUsersAreWhatSshTakes() {
        XCTAssertTrue(NookMachines.isValidUser("micha"))
        XCTAssertTrue(NookMachines.isValidUser("first.last-2"))
        XCTAssertFalse(NookMachines.isValidUser(""))
        XCTAssertFalse(NookMachines.isValidUser("-oProxyCommand"))
        XCTAssertFalse(NookMachines.isValidUser("me\nHost *"))
        XCTAssertFalse(NookMachines.isValidUser("root user"))
    }

    /// The answer to `tunnel` and the SSH server's first words can come in the same bytes: only the answer is a frame.
    func testTheFirstFrameLeavesTheTunnelsBytes() throws {
        var reader = CompanionFrameReader()
        let answer = Data("{\"id\":\"1\",\"ok\":true}".utf8)
        var bytes = try XCTUnwrap(CompanionFrameReader.frame(answer))
        bytes.append(Data("SSH-2.0-OpenSSH_9.6\r\n".utf8))
        XCTAssertNil(reader.firstFrame(bytes.prefix(3)))
        XCTAssertEqual(reader.firstFrame(bytes.dropFirst(3)), answer)
        XCTAssertFalse(reader.overflowed)
        XCTAssertEqual(String(data: reader.takeRest(), encoding: .utf8), "SSH-2.0-OpenSSH_9.6\r\n")
        XCTAssertTrue(reader.takeRest().isEmpty)
    }

    func testTheMachineAnswerReadsWhatItGets() throws {
        let json = #"{"id":"1","ok":true,"machine":{"user":"micha","ready":true,"agents":["claude"]}}"#
        let response = try JSONDecoder().decode(CompanionResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.machine, MachineDigest(user: "micha", ready: true, agents: ["claude"]))
        let partial = try JSONDecoder().decode(MachineDigest.self, from: Data(#"{"message":"sshInWsl"}"#.utf8))
        XCTAssertEqual(partial.message.flatMap(MachineDigest.Missing.init(rawValue:)), .sshInWsl)
        XCTAssertFalse(partial.ready)
    }

    func testOnlyAMachineIsAnswered() {
        // Every op has its entry; a phone is refused where they are handled.
        XCTAssertEqual(CompanionScopes.table[.machine], .always)
        XCTAssertEqual(CompanionScopes.table[.tunnel], .always)
        XCTAssertFalse(CommandReceipts.keeps(.tunnel))
        XCTAssertFalse(CommandReceipts.keeps(.machine))
    }

    func testWhatAMachineSaysUpdatesItsRelayAndAddresses() {
        let machine = NookMachine(id: "a", name: "PC", alias: "pc.nook", user: "me", host: "pc.local", port: 5000,
                                  endpoints: [CompanionEndpoint(host: "192.168.1.2", port: 5000)])
        // The relay turned on there after pairing.
        let on = machine.reporting(endpoints: nil, relay: "https://relay.example.com")
        XCTAssertEqual(on.relay, "https://relay.example.com")
        XCTAssertEqual(on.endpoints, machine.endpoints, "no addresses said: the known ones stay")
        XCTAssertEqual(NookMachines.routes(on).last, .viaRelay("https://relay.example.com"))
        // Turned off again: an empty relay.
        XCTAssertNil(on.reporting(endpoints: nil, relay: "").relay)
        // Not mentioned: the relay stays.
        let moved = on.reporting(endpoints: [CompanionEndpoint(host: "10.0.0.5", port: 5000)], relay: nil)
        XCTAssertEqual(moved.relay, "https://relay.example.com")
        XCTAssertEqual(moved.endpoints.map(\.host), ["10.0.0.5"])
    }

    func testATunnelAsksAgainOnlyNowAndThen() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(NookMachines.shouldRefresh(lastAsked: nil, now: now))
        XCTAssertFalse(NookMachines.shouldRefresh(lastAsked: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(NookMachines.shouldRefresh(lastAsked: now.addingTimeInterval(-NookMachines.refreshInterval), now: now))
        // A clock that went back does not stop it for good.
        XCTAssertTrue(NookMachines.shouldRefresh(lastAsked: now.addingTimeInterval(3600), now: now))
    }
}
