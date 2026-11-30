import XCTest
import SQLite3

/// The copy of the data before a step back to Stable (`DowngradeBackup`); the Rust twin is `updates::backup`.
final class DowngradeBackupTests: XCTestCase {
    private func date(_ second: Int) -> Date {
        var parts = DateComponents(year: 2026, month: 11, day: 30, hour: 12, minute: 0, second: second)
        parts.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: parts)!
    }

    func testNamesSortByTimeAndKeepOnlySafeCharacters() {
        XCTAssertEqual(DowngradeBackup.folderName(from: "0.3.0-beta.2", at: date(5)), "before-0.3.0-beta.2-20261130-120005000")
        XCTAssertEqual(DowngradeBackup.folderName(from: "../x", at: date(0)), "before-..x-20261130-120000000")
        XCTAssertEqual(DowngradeBackup.time(of: "before-ü-20261130-120005000"), "20261130-120005000")
        XCTAssertTrue(DowngradeBackup.isCopied("nook.sqlite"))
        XCTAssertTrue(DowngradeBackup.isCopied("nooks.json"))
        for name in ["nook.sqlite-wal", "nook.sqlite-shm", ".DS_Store", "hub.sock"] {
            XCTAssertFalse(DowngradeBackup.isCopied(name), name)
        }
    }

    func testCopiesTheFilesOfTheDataFolderAndKeepsThree() throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent("nook-downgrade-backup-\(UUID().uuidString)")
        try fm.createDirectory(at: support.appendingPathComponent("models"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: support) }
        try Data("{\"new\":true}".utf8).write(to: support.appendingPathComponent("nooks.json"))
        try Data("model".utf8).write(to: support.appendingPathComponent("models/big.bin"))
        // A damaged database Nook moved aside, and the session history in `workspace`.
        try Data("not a database".utf8).write(to: support.appendingPathComponent("nook.damaged-20261112-101500.sqlite"))
        try fm.createDirectory(at: support.appendingPathComponent("workspace/events"), withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: support.appendingPathComponent("workspace/runs.json"))
        try Data("{}".utf8).write(to: support.appendingPathComponent("workspace/events/1.jsonl"))
        // An open database in WAL mode with a row that sits only in the -wal file.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(support.appendingPathComponent("nook.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('kept');", nil, nil, nil), SQLITE_OK)

        let copy = try DowngradeBackup.make(support: support, from: "0.3.0-beta.2", at: date(1))
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("nooks.json")), Data("{\"new\":true}".utf8))
        XCTAssertFalse(fm.fileExists(atPath: copy.appendingPathComponent("models").path), "folders stay out")
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("nook.damaged-20261112-101500.sqlite")), Data("not a database".utf8),
                       "a file SQLite cannot read is copied as it is")
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("workspace/runs.json")), Data("[]".utf8))
        XCTAssertFalse(fm.fileExists(atPath: copy.appendingPathComponent("workspace/events").path))
        XCTAssertFalse(fm.fileExists(atPath: copy.appendingPathComponent("nook.sqlite-wal").path))
        var copied: OpaquePointer?
        XCTAssertEqual(sqlite3_open(copy.appendingPathComponent("nook.sqlite").path, &copied), SQLITE_OK)
        defer { sqlite3_close(copied) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(copied, "SELECT v FROM t", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "kept", "the copy holds what was still in the -wal")
        sqlite3_finalize(statement)

        // Two in the same millisecond land in two folders.
        let same = try DowngradeBackup.make(support: support, from: "0.3.0-beta.2", at: date(1))
        XCTAssertNotEqual(same, copy)
        for second in 2...3 {
            try DowngradeBackup.make(support: support, from: "0.3.0-beta.2", at: date(second))
        }
        let left = try fm.contentsOfDirectory(atPath: support.appendingPathComponent(DowngradeBackup.folder).path)
        XCTAssertEqual(left.count, DowngradeBackup.keep)
        XCTAssertFalse(left.contains(DowngradeBackup.folderName(from: "0.3.0-beta.2", at: date(1))), "the oldest went")
    }
}
