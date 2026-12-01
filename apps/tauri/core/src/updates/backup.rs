//! The copy Nook makes of its data before it steps back to an older release (a beta moved to Stable). An older build
//! leaves tables and fields it does not know alone in most places, but it may rewrite a settings file without them;
//! this copy is how you get them back. The Mac does the same in `DowngradeBackup.swift`.
//!
//! What is copied: every file directly in the data folder and directly in its `workspace` folder (the databases, the
//! session history and the JSON files), not the other folders (models, caches, downloads, logs), so it stays a copy of
//! your data and not of what can be downloaded again. A database is copied with `VACUUM INTO`, which reads a
//! consistent snapshot while Nook keeps it open; its `-wal` and `-shm` are not needed then. A file that SQLite cannot
//! read (a damaged database Nook moved aside) is copied byte for byte instead, so it never blocks the copy.

use std::path::{Path, PathBuf};

use chrono::{DateTime, Utc};

/// The folder in the data folder that holds the copies.
pub const BACKUPS_FOLDER: &str = "Backups";
/// How many copies are kept; the oldest goes when a new one is made.
pub const KEEP: usize = 3;
/// The folders whose files are copied, relative to the data folder ("" is the data folder itself).
pub const FOLDERS: [&str; 2] = ["", "workspace"];
/// The length of the time at the end of a copy's name (`%Y%m%d-%H%M%S%3f`).
const TIME_LENGTH: usize = 18;

/// The folder name for a copy of `from` made at `at`: `before-<version>-<UTC time>`, so the time at the end orders them.
pub fn folder_name(from: &str, at: DateTime<Utc>) -> String {
    let version: String = from.chars().filter(|c| c.is_ascii_alphanumeric() || ".-".contains(*c)).collect();
    format!("before-{version}-{}", at.format("%Y%m%d-%H%M%S%3f"))
}

/// Whether a file goes into the copy: not a database's `-wal`/`-shm`/`-journal` (the database copy already holds
/// them), not a lock or socket, not a hidden file.
pub fn is_copied(name: &str) -> bool {
    !name.starts_with('.')
        && !name.ends_with("-wal")
        && !name.ends_with("-shm")
        && !name.ends_with("-journal")
        && !name.ends_with(".lock")
        && !name.ends_with(".sock")
}

/// Copies the data of `support` into `Backups/before-<from>-<time>` and removes copies beyond `KEEP`. Returns the new
/// folder. Fails as a whole when a file cannot be copied, so a step back never starts without its copy.
pub fn make(support: &Path, from: &str, at: DateTime<Utc>) -> std::io::Result<PathBuf> {
    let root = support.join(BACKUPS_FOLDER);
    std::fs::create_dir_all(&root)?;
    // Two copies in the same millisecond get the next free one, so a copy never lands in another.
    let mut when = at;
    let target = loop {
        let candidate = root.join(folder_name(from, when));
        match std::fs::create_dir(&candidate) {
            Ok(()) => break candidate,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => when += chrono::Duration::milliseconds(1),
            Err(e) => return Err(e),
        }
    };
    let result = FOLDERS.iter().try_for_each(|folder| copy_files(&support.join(folder), &target.join(folder)));
    if let Err(error) = result {
        let _ = std::fs::remove_dir_all(&target);
        return Err(error);
    }
    prune(&root, KEEP);
    Ok(target)
}

fn copy_files(source: &Path, target: &Path) -> std::io::Result<()> {
    let entries = match std::fs::read_dir(source) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    std::fs::create_dir_all(target)?;
    for entry in entries {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let name = entry.file_name();
        let Some(text) = name.to_str() else { continue };
        if !is_copied(text) {
            continue;
        }
        let from = entry.path();
        let to = target.join(&name);
        if text.ends_with(".sqlite") || text.ends_with(".db") {
            if snapshot(&from, &to).is_err() {
                // Not a database SQLite can read: keep it as it is, with its -wal when there is one.
                let _ = std::fs::remove_file(&to);
                std::fs::copy(&from, &to)?;
                let wal = PathBuf::from(format!("{}-wal", from.display()));
                if wal.is_file() {
                    std::fs::copy(&wal, PathBuf::from(format!("{}-wal", to.display())))?;
                }
            }
        } else {
            std::fs::copy(&from, &to)?;
        }
    }
    Ok(())
}

/// A consistent copy of an open database.
fn snapshot(source: &Path, destination: &Path) -> rusqlite::Result<()> {
    let connection = rusqlite::Connection::open_with_flags(source, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    connection.busy_timeout(std::time::Duration::from_secs(10))?;
    connection.execute("VACUUM INTO ?1", [destination.to_string_lossy()])?;
    Ok(())
}

/// The time at the end of a copy's name, which orders the copies across versions.
fn time_of(name: &str) -> String {
    let chars: Vec<char> = name.chars().collect();
    chars[chars.len().saturating_sub(TIME_LENGTH)..].iter().collect()
}

/// Keeps the `keep` newest `before-*` copies.
fn prune(root: &Path, keep: usize) {
    let Ok(entries) = std::fs::read_dir(root) else { return };
    let mut copies: Vec<(String, PathBuf)> = entries
        .filter_map(Result::ok)
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .filter_map(|e| e.file_name().into_string().ok().map(|n| (n, e.path())))
        .filter(|(n, _)| n.starts_with("before-"))
        .collect();
    copies.sort_by_key(|(name, _)| time_of(name));
    let extra = copies.len().saturating_sub(keep);
    for (_, old) in copies.into_iter().take(extra) {
        let _ = std::fs::remove_dir_all(old);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn at(second: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(2026, 11, 30, 12, 0, second).unwrap()
    }

    #[test]
    fn names_sort_by_time_and_keep_only_safe_characters() {
        assert_eq!(folder_name("0.3.0-beta.2", at(5)), "before-0.3.0-beta.2-20261130-120005000");
        assert_eq!(folder_name("../x", at(0)), "before-..x-20261130-120000000");
        assert_eq!(time_of("before-ü-20261130-120005000"), "20261130-120005000", "a name with other characters does not panic");
        assert_eq!(time_of("before-"), "before-");
        assert!(is_copied("nook.sqlite") && is_copied("settings.json"));
        assert!(!is_copied("nook.sqlite-wal") && !is_copied("nook.sqlite-shm") && !is_copied(".DS_Store") && !is_copied("hub.sock"));
    }

    #[test]
    fn copies_the_files_of_the_data_folder_and_keeps_three() {
        let support = std::env::temp_dir().join(format!("nook-downgrade-backup-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(support.join("models")).unwrap();
        std::fs::write(support.join("settings.json"), b"{\"new\":true}").unwrap();
        std::fs::write(support.join("models/big.bin"), b"model").unwrap();
        // A damaged database Nook moved aside, and the session history in `workspace`.
        std::fs::write(support.join("nook.damaged-20261112-101500.sqlite"), b"not a database").unwrap();
        std::fs::create_dir_all(support.join("workspace/events")).unwrap();
        std::fs::write(support.join("workspace/runs.json"), b"[]").unwrap();
        std::fs::write(support.join("workspace/events/1.jsonl"), b"{}").unwrap();
        // An open database in WAL mode with a row that sits only in the -wal file.
        let db = rusqlite::Connection::open(support.join("nook.sqlite")).unwrap();
        db.pragma_update(None, "journal_mode", "WAL").unwrap();
        db.execute_batch("CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('kept');").unwrap();

        let copy = make(&support, "0.3.0-beta.2", at(1)).unwrap();
        assert_eq!(std::fs::read(copy.join("settings.json")).unwrap(), b"{\"new\":true}");
        assert!(!copy.join("models").exists(), "folders stay out");
        assert_eq!(std::fs::read(copy.join("nook.damaged-20261112-101500.sqlite")).unwrap(), b"not a database", "copied as it is");
        assert_eq!(std::fs::read(copy.join("workspace/runs.json")).unwrap(), b"[]");
        assert!(!copy.join("workspace/events").exists());
        assert!(!copy.join("nook.sqlite-wal").exists());
        // Closed again before pruning: Windows cannot remove a folder with an open database in it.
        {
            let copied = rusqlite::Connection::open(copy.join("nook.sqlite")).unwrap();
            let value: String = copied.query_row("SELECT v FROM t", [], |r| r.get(0)).unwrap();
            assert_eq!(value, "kept", "the copy holds what was still in the -wal");
        }

        // Two in the same millisecond land in two folders.
        let same = make(&support, "0.3.0-beta.2", at(1)).unwrap();
        assert_ne!(same, copy);
        for second in 2..=3 {
            make(&support, "0.3.0-beta.2", at(second)).unwrap();
        }
        let mut left: Vec<String> =
            std::fs::read_dir(support.join(BACKUPS_FOLDER)).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        left.sort();
        assert_eq!(left.len(), KEEP);
        assert!(!left.contains(&folder_name("0.3.0-beta.2", at(1))), "the oldest went");
        drop(db);
        let _ = std::fs::remove_dir_all(&support);
    }
}
