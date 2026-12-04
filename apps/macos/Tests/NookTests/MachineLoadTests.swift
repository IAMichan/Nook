import XCTest

final class MachineLoadTests: XCTestCase {
    private func reading(load: Double? = nil, cores: Int? = 8, memory: Double? = nil, disk: Double? = nil) -> MachineLoadReading {
        MachineLoadReading(loadAverage: load, cores: cores, memoryUsed: memory, diskFree: disk)
    }

    func testHeavyNeedsAClearMarginAndEndsOnlyBelowTheLowerLine() {
        XCTAssertEqual(MachineLoad.reasons(reading(load: 11)), [], "1.4 per core is busy, not piling on")
        XCTAssertEqual(MachineLoad.reasons(reading(load: 12)), [.cpu])
        // Once heavy, it stays so until it drops below 1.0 per core.
        XCTAssertEqual(MachineLoad.reasons(reading(load: 9), was: [.cpu]), [.cpu])
        XCTAssertEqual(MachineLoad.reasons(reading(load: 7.9), was: [.cpu]), [])
        XCTAssertEqual(MachineLoad.reasons(reading(memory: 0.93)), [.memory])
        XCTAssertEqual(MachineLoad.reasons(reading(memory: 0.88), was: [.memory]), [.memory])
        XCTAssertEqual(MachineLoad.reasons(reading(memory: 0.88)), [])
        XCTAssertEqual(MachineLoad.reasons(reading(disk: 0.04)), [.disk])
        XCTAssertEqual(MachineLoad.reasons(reading(disk: 0.07), was: [.disk]), [.disk])
        XCTAssertEqual(MachineLoad.reasons(reading(disk: 0.07)), [])
        XCTAssertEqual(MachineLoad.reasons(reading(load: 40, cores: nil)), [], "no cores, no load per core")
    }

    func testTheRemoteOutputIsRead() {
        let linux = MachineLoad.parse("load 17.52\ncores 8\nmem 16384000 819200\ndisk 100000 30000\n")
        XCTAssertEqual(linux.loadAverage, 17.52)
        XCTAssertEqual(linux.cores, 8)
        XCTAssertEqual(linux.memoryUsed ?? 0, 0.95, accuracy: 0.0001)
        XCTAssertEqual(linux.diskFree ?? 0, 0.3, accuracy: 0.0001)
        // A Mac machine: no memory line, a comma in the load from its locale, junk ignored.
        let mac = MachineLoad.parse("load 3,25\ncores \ndisk 0 0\nhello\n")
        XCTAssertEqual(mac, MachineLoadReading(loadAverage: 3.25, cores: nil, memoryUsed: nil, diskFree: nil))
    }

    func testTheScriptRunsOnThisComputer() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", MachineLoad.script, "sh", NSTemporaryDirectory()], timeout: 20)
        let parsed = MachineLoad.parse(output.stdout)
        XCTAssertNotNil(parsed.loadAverage, output.stdout)
        XCTAssertNotNil(parsed.cores, output.stdout)
        XCTAssertNotNil(parsed.diskFree, output.stdout)
    }

    func testEachSessionHearsOfAnEpisodeOnce() {
        var episodes = LoadEpisodes()
        let a = UUID(), b = UUID()
        XCTAssertFalse(episodes.record(place: "mac", reading: reading(load: 2)))
        XCTAssertNil(episodes.take(session: a, place: "mac"), "calm: nothing to say")

        XCTAssertTrue(episodes.record(place: "mac", reading: reading(load: 16)))
        let first = episodes.take(session: a, place: "mac")
        XCTAssertEqual(first?.reasons, [.cpu])
        XCTAssertNil(episodes.take(session: a, place: "mac"), "once per episode")
        XCTAssertNotNil(episodes.take(session: b, place: "mac"), "another session hears of it too")
        XCTAssertNil(episodes.take(session: a, place: "box"), "another place is calm")

        // Still heavy, now for memory as well: the same episode, said once.
        XCTAssertFalse(episodes.record(place: "mac", reading: reading(load: 10, memory: 0.95)))
        XCTAssertNil(episodes.take(session: a, place: "mac"))
        XCTAssertEqual(episodes.current["mac"]?.reasons, [.cpu, .memory])

        // Calm again, then heavy: a new episode, a new note.
        XCTAssertTrue(episodes.record(place: "mac", reading: reading(load: 4, memory: 0.5)))
        XCTAssertNil(episodes.current["mac"])
        XCTAssertTrue(episodes.record(place: "mac", reading: reading(disk: 0.01)))
        XCTAssertEqual(episodes.take(session: a, place: "mac")?.reasons, [.disk])
        episodes.forget(session: a)
        XCTAssertNotNil(episodes.take(session: a, place: "mac"), "a forgotten session starts over")
    }

    func testTheNoteSaysWhereWhyAndWhatToDo() {
        let note = MachineLoad.note(place: "buildbox", reasons: [.disk, .cpu],
                                    reading: reading(load: 17.5, cores: 8, disk: 0.03))
        XCTAssertTrue(note.hasPrefix("Nook: buildbox is under heavy load right now: the processors are busy (load 17.5 on 8 cores); the disk is nearly full (3 % free)."), note)
        XCTAssertTrue(note.contains("Avoid heavy parallel builds"))
    }
}
