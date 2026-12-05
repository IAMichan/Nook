import XCTest

final class PortForwardsTests: XCTestCase {
    func testSsListenersInTheSessionsFolderAreFound() {
        let output = """
        @@ss
        LISTEN 0      511          0.0.0.0:3000       0.0.0.0:*    users:(("node",pid=4242,fd=21))
        LISTEN 0      511             [::]:3000          [::]:*    users:(("node",pid=4242,fd=22))
        LISTEN 0      128        127.0.0.1:5173       0.0.0.0:*    users:(("vite",pid=77,fd=3))
        LISTEN 0      128        127.0.0.1:5432       0.0.0.0:*    users:(("postgres",pid=90,fd=5))
        LISTEN 0      128          0.0.0.0:8080       0.0.0.0:*    users:(("python3",pid=12,fd=3))
        LISTEN 0      128          0.0.0.0:22         0.0.0.0:*
        @@cwd
        4242 /home/me/.nook/worktrees/app/x
        77 /home/me/.nook/worktrees/app/x/web
        90 /home/me/.nook/worktrees/app/x
        12 /home/me/other
        """
        let ports = RemotePortScan.parse(output, folder: "/home/me/.nook/worktrees/app/x/")
        XCTAssertEqual(ports, [RemotePort(port: 3000, command: "node"), RemotePort(port: 5173, command: "vite")],
                       "one per port, the database and other folders left out")
        XCTAssertTrue(RemotePortScan.parse(output, folder: "").isEmpty)
        XCTAssertTrue(RemotePortScan.parse(output, folder: "/home/me/.nook/worktrees/app/xy").isEmpty, "a sibling folder")
    }

    func testLsofListenersOnAMacMachineAreFound() {
        let output = """
        @@lsof
        p501
        cnode
        n*:3000
        n[::1]:3000
        p600
        cruby
        n127.0.0.1:4567
        @@lsofcwd
        p501
        fcwd
        n/Users/me/app
        p600
        fcwd
        n/Users/me/elsewhere
        """
        XCTAssertEqual(RemotePortScan.parse(output, folder: "/Users/me/app"), [RemotePort(port: 3000, command: "node")])
    }

    func testAddressesAndPortsAreParsed() {
        XCTAssertEqual(RemotePortScan.port(ofAddress: "[::]:5173"), 5173)
        XCTAssertEqual(RemotePortScan.port(ofAddress: "*:8080"), 8080)
        XCTAssertNil(RemotePortScan.port(ofAddress: "0.0.0.0:*"))
        XCTAssertNil(RemotePortScan.port(ofAddress: "host:99999"))
        let line = RemotePortScan.ssLine(#"LISTEN 0 511 0.0.0.0:3000 0.0.0.0:* users:(("next-server (v1",pid=99,fd=1))"#)
        XCTAssertEqual(line?.port, 3000)
        XCTAssertEqual(line?.pid, 99)
        XCTAssertEqual(line?.command, "next-server (v1")
    }

    func testLocalAddressesTheAgentPrintedAreOffered() {
        let text = """
          VITE v5.0  ready in 300 ms
          ➜  Local:   http://localhost:5173/
          ➜  Network: http://192.168.1.4:5173/
        Server on http://127.0.0.1:3000 and http://0.0.0.0:3000/api, docs at https://[::1]:8443/docs
        postgres://localhost:5432/db is not a page, nor http://localhost:9229 (a debugger), nor http://localhost:123456
        """
        XCTAssertEqual(RemotePortScan.ports(inOutput: text), [5173, 3000, 8443])
        XCTAssertEqual(RemotePortScan.ports(inOutput: "no addresses here"), [])
    }

    func testAForwardTakesTheSamePortHereWhenItIsFree() {
        XCTAssertEqual(PortForwardPlan.localPort(for: 3000, taken: [], isFree: { _ in true }), 3000)
        XCTAssertEqual(PortForwardPlan.localPort(for: 3000, taken: [3000], isFree: { $0 != 3001 }), 3002)
        XCTAssertEqual(PortForwardPlan.localPort(for: 80, taken: [], isFree: { _ in true }), 1024, "no privileged port here")
        XCTAssertNil(PortForwardPlan.localPort(for: 3000, taken: [], span: 2, isFree: { _ in false }))
    }

    func testTheForwardOnlyListensOnThisMac() {
        let machine = RemoteMachine(id: "box", name: "Box", host: "me@box", port: 2222, identityFile: "~/.ssh/box")
        let arguments = PortForwardPlan.sshArguments(target: RemoteTarget(machine: machine, directory: "~"), localPort: 3001,
                                                     remotePort: 3000, password: nil)
        XCTAssertEqual(arguments.prefix(4), ["-N", "-T", "-o", "BatchMode=yes"])
        XCTAssertTrue(arguments.contains("127.0.0.1:3001:localhost:3000"))
        XCTAssertTrue(arguments.contains("ExitOnForwardFailure=yes"))
        XCTAssertEqual(Array(arguments.suffix(2)), ["--", "me@box"])
        XCTAssertTrue(arguments.contains("2222"))
    }

    func testForwardsAreListedPerMachine() {
        let forwards = [PortForward(machineID: "b", machineName: "B", remotePort: 8080, localPort: 8080),
                        PortForward(machineID: "a", machineName: "A", remotePort: 5173, localPort: 5173),
                        PortForward(machineID: "a", machineName: "A", remotePort: 3000, localPort: 3001),
                        PortForward(machineID: "gone", machineName: "Gone", remotePort: 1, localPort: 1)]
        let grouped = PortForwardPlan.grouped(forwards, machineOrder: ["a", "b"])
        XCTAssertEqual(grouped.map(\.machineID), ["a", "b", "gone"])
        XCTAssertEqual(grouped[0].forwards.map(\.remotePort), [3000, 5173])
        XCTAssertEqual(forwards[2].url.absoluteString, "http://localhost:3001")
        XCTAssertEqual(forwards[2].id, "a:3000")
    }
}
