import Foundation

/// A small thread-safe map for the git answers below. Every value it keeps is checked against what makes it true (an
/// object id, a file date) before it is handed out, so it can save a git process but never return a stale answer.
final class LockedMemo<Key: Hashable, Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Key: Value] = [:]
    private var order: [Key] = []
    private let limit: Int

    /// `limit`: the most entries kept; the oldest go first.
    init(limit: Int = 256) {
        self.limit = limit
    }

    subscript(key: Key) -> Value? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return values[key]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { order.append(key) }
                while order.count > limit { values[order.removeFirst()] = nil }
            } else if values.removeValue(forKey: key) != nil {
                order.removeAll { $0 == key }
            }
        }
    }

    func removeAll(where shouldRemove: (Key) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        let gone = values.keys.filter(shouldRemove)
        for key in gone { values[key] = nil }
        if !gone.isEmpty { order.removeAll { values[$0] == nil } }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.count
    }
}

/// The last snapshot made of each folder (`GitService.checkpoint`). A turn that changed no file writes the same tree
/// again: then the new ref points at the commit made for it before (or at HEAD itself, when the files are HEAD's)
/// instead of a new, identical commit.
enum CheckpointReuse {
    struct Snapshot: Equatable, Sendable {
        /// The HEAD it was taken at; nil before the first commit.
        var head: String?
        var tree: String
        var commit: String
    }

    static let memo = LockedMemo<String, Snapshot>(limit: 128)

    static func key(directory: String, remote: RemoteTarget?) -> String {
        "\(remote?.machineID ?? "")|\(directory)"
    }

    /// The commit a new snapshot of `tree` taken at `head` can point at instead of a new one: HEAD itself when the files
    /// are exactly HEAD's (what `checkpointHead` does for a fresh worktree), else the last snapshot when it holds the same
    /// tree on the same HEAD (a checkpoint commit's parent is HEAD, so that is the commit a new one would equal). Nil:
    /// make a new commit.
    static func reusable(tree: String, head: String?, headTree: String?, last: Snapshot?) -> String? {
        if let head, !head.isEmpty, let headTree, headTree == tree { return head }
        if let last, last.tree == tree, last.head == head { return last.commit }
        return nil
    }

    /// Forgets a folder's last snapshot: its refs were removed, so the commit may no longer be kept by Git.
    static func forget(directory: String, remote: RemoteTarget?) {
        memo[key(directory: directory, remote: remote)] = nil
    }
}

/// Where a branch left its base (`GitService.branchPoint`), per the commits it was worked out from. Commits never change,
/// so an answer stays true for as long as HEAD, MERGE_HEAD and the base point where they did; a ref that moves gives a new
/// key. Shared by every session and panel that looks at the same branch.
enum BranchPointCache {
    struct Answer: Equatable, Sendable {
        var point: String?
    }

    static let memo = LockedMemo<String, Answer>(limit: 256)

    static func key(base: String, heads: [String]) -> String {
        ([base] + heads).joined(separator: " ")
    }
}

/// A folder's remote URL (`git remote get-url`), kept while the config files that decide it keep their date, size and
/// inode: the repository's own config (shared by its worktrees), a worktree's `config.worktree`, and the user's and the
/// system's config (`url.<base>.insteadOf` rewrites the answer). Git writes its config through a lock file and a rename,
/// so a change always shows. Not kept when a config includes another file or the environment points git elsewhere.
enum RemoteURLCache {
    struct Entry: Equatable, Sendable {
        var signature: [String]
        var url: String?
    }

    static let memo = LockedMemo<String, Entry>(limit: 256)

    /// Variables with which git reads other config files than the ones `configFiles` finds.
    static let configVariables = ["GIT_DIR", "GIT_COMMON_DIR", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
                                  "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_NOSYSTEM", "XDG_CONFIG_HOME"]

    static func key(directory: String, remote: String) -> String {
        "\(remote)|\(directory)"
    }

    /// The config files git reads for `directory` (in a repository or one of its worktrees, at any depth), or nil when
    /// they cannot be found for certain.
    static func configFiles(for directory: String, home: String = NSHomeDirectory(),
                            fileManager: FileManager = .default) -> [String]? {
        var folder = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        var gitDir: URL?
        while true {
            let dotGit = folder.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    gitDir = dotGit
                } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir: ") {
                    let path = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces)
                    gitDir = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
                }
                break
            }
            // Stop at the root by its path: on some macOS versions the root's `deletingLastPathComponent()` is "/.."
            // instead of "/" itself, which would climb forever.
            guard folder.path != "/", !folder.path.isEmpty else { break }
            let parent = folder.deletingLastPathComponent().standardizedFileURL
            guard parent.path != folder.path, !parent.path.hasSuffix("/..") else { break }
            folder = parent
        }
        guard let gitDir, fileManager.fileExists(atPath: gitDir.path) else { return nil }
        var common = gitDir
        if let text = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            common = URL(fileURLWithPath: path, relativeTo: gitDir.appendingPathComponent("x")).standardizedFileURL
        }
        return [common.appendingPathComponent("config").path, gitDir.appendingPathComponent("config.worktree").path,
                (home as NSString).appendingPathComponent(".gitconfig"),
                (home as NSString).appendingPathComponent(".config/git/config"), "/etc/gitconfig"]
    }

    /// What has to stay the same for a kept answer to hold: each file's date, size and inode ("-" when it is not there).
    /// Nil when it cannot be told: the environment redirects git, or a config includes another file.
    static func signature(for directory: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                          home: String = NSHomeDirectory(), fileManager: FileManager = .default) -> [String]? {
        guard !configVariables.contains(where: { environment[$0] != nil }),
              let files = configFiles(for: directory, home: home, fileManager: fileManager) else { return nil }
        var signature: [String] = []
        for file in files {
            guard let attributes = try? fileManager.attributesOfItem(atPath: file) else {
                signature.append("\(file):-")
                continue
            }
            let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue ?? 0
            signature.append("\(file):\(date):\(size):\(inode)")
        }
        return signature
    }

    /// Whether a config file pulls in another one (`[include]`, `[includeIf …]`), whose changes the signature would miss.
    static func includesOtherFiles(_ files: [String]) -> Bool {
        files.contains { file in
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return false }
            return text.range(of: "[include", options: .caseInsensitive) != nil
        }
    }
}
