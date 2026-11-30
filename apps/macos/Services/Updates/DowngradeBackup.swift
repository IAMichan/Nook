import Foundation
import SQLite3

/// The copy Nook makes of its data before it steps back to an older release (a beta moved to Stable). An older build
/// leaves tables and fields it does not know alone in most places, but it may rewrite a settings file without them; this
/// copy is how you get them back. Windows and Linux do the same in `nook_core::updates::backup`.
///
/// What is copied: every file directly in the data folder and directly in its `workspace` folder (the databases, the
/// session history and the JSON files), not the other folders (models, caches, the rollback, logs), so it stays a copy
/// of your data and not of what can be downloaded again. A database is copied with `VACUUM INTO`, which reads a
/// consistent snapshot while Nook keeps it open; its `-wal` and `-shm` are not needed then. A file that SQLite cannot
/// read (a damaged database Nook moved aside) is copied byte for byte instead, so it never blocks the copy.
enum DowngradeBackup {
    /// The folder in the data folder that holds the copies.
    static let folder = "Backups"
    /// How many copies are kept; the oldest goes when a new one is made.
    static let keep = 3
    /// The folders whose files are copied, relative to the data folder ("" is the data folder itself).
    static let folders = ["", "workspace"]
    /// The length of the time at the end of a copy's name (`yyyyMMdd-HHmmssSSS`).
    private static let timeLength = 18

    /// `before-<version>-<UTC time>`, so the time at the end orders them.
    static func folderName(from version: String, at date: Date) -> String {
        let safe = String(String.UnicodeScalarView(version.unicodeScalars.filter {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-")
        }))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmssSSS"
        return "before-\(safe)-\(formatter.string(from: date))"
    }

    /// Whether a file goes into the copy: not a database's `-wal`/`-shm`/`-journal` (the database copy already holds
    /// them), not a lock or socket, not a hidden file.
    static func isCopied(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.hasSuffix("-wal") && !name.hasSuffix("-shm") && !name.hasSuffix("-journal")
            && !name.hasSuffix(".lock") && !name.hasSuffix(".sock")
    }

    /// The time at the end of a copy's name, which orders the copies across versions.
    static func time(of name: String) -> String { String(name.suffix(timeLength)) }

    /// Copies the data of `support` into `Backups/before-<from>-<time>` and removes copies beyond `keep`. Returns the
    /// new folder. Throws as a whole when a file cannot be copied, so a step back never starts without its copy.
    @discardableResult
    static func make(support: URL, from version: String, at date: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let root = support.appendingPathComponent(folder, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Two copies in the same millisecond get the next free one, so a copy never lands in another.
        var when = date
        var target = root.appendingPathComponent(folderName(from: version, at: when), isDirectory: true)
        while fm.fileExists(atPath: target.path) {
            when = when.addingTimeInterval(0.001)
            target = root.appendingPathComponent(folderName(from: version, at: when), isDirectory: true)
        }
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        do {
            for sub in folders {
                let source = sub.isEmpty ? support : support.appendingPathComponent(sub, isDirectory: true)
                let destination = sub.isEmpty ? target : target.appendingPathComponent(sub, isDirectory: true)
                try copyFiles(from: source, to: destination)
            }
        } catch {
            try? fm.removeItem(at: target)
            throw error
        }
        prune(root)
        return target
    }

    private static func copyFiles(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey])
        for item in items where isCopied(item.lastPathComponent) {
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let destination = target.appendingPathComponent(item.lastPathComponent)
            if item.pathExtension == "sqlite" || item.pathExtension == "db" {
                if !snapshot(item, to: destination) {
                    // Not a database SQLite can read: keep it as it is, with its -wal when there is one.
                    try? fm.removeItem(at: destination)
                    try fm.copyItem(at: item, to: destination)
                    let wal = URL(fileURLWithPath: item.path + "-wal")
                    if fm.fileExists(atPath: wal.path) {
                        try fm.copyItem(at: wal, to: URL(fileURLWithPath: destination.path + "-wal"))
                    }
                }
            } else {
                try fm.copyItem(at: item, to: destination)
            }
        }
    }

    /// A consistent copy of an open database; false when SQLite cannot read it.
    private static func snapshot(_ source: URL, to destination: URL) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(source.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        sqlite3_busy_timeout(db, 10_000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "VACUUM INTO ?1", -1, &statement, nil) == SQLITE_OK else { return false }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, destination.path, -1, transient)
        return sqlite3_step(statement) == SQLITE_DONE
    }

    /// Keeps the `keep` newest `before-*` copies.
    private static func prune(_ root: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let copies = names.filter { $0.hasPrefix("before-") }.sorted { time(of: $0) < time(of: $1) }
        for old in copies.dropLast(keep) {
            try? fm.removeItem(at: root.appendingPathComponent(old))
        }
    }
}
