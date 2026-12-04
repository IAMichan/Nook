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
