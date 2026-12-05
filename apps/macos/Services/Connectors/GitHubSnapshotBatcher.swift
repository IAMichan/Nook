import Foundation

/// Gathers the pull request reads that come in close together (a sweep of watched pull requests, the badges that wake on
/// the same beat) and sends them as one GraphQL request per account, up to `GitHubPullRequestSnapshotQuery.batchLimit`
/// at a time, as t3code's request resolver batches its summaries. Foundation only: the request itself is `send`, so tests
/// give their own.
///
/// Fingerprint first, as t3code polls: when a pull request in a batch was read in full not long ago, a cheap request
/// asks only the batch's fingerprints (`updatedAt`, head commit, note counts, check counts per state and merge state;
/// `GitHubPullRequestSnapshotQuery.fingerprintFragment`), and only the ones whose fingerprint moved are read in full; the
/// rest answer with the snapshot they had. Every snapshot is read in full again after `maxAge` (an edited comment moves
/// no fingerprint field).
actor GitHubSnapshotBatcher {
    /// What a read came back with.
    enum Answer: Equatable, Sendable {
        case snapshot(PullRequestSnapshot)
        /// GitHub answered, without this pull request (missing, or hidden from this account).
        case missing
        /// The request failed as a whole (network, limit, refused): the caller tries the REST read.
        case failed
    }

    /// Sends a batch body with an account's token; the decoded answer, or nil when it failed.
    typealias Send = @Sendable (_ body: Data, _ token: String) async -> [String: Any]?

    private struct Waiting {
        var repo: String
        var number: Int
        var reply: CheckedContinuation<Answer, Never>
    }

    /// A full read kept for the next fingerprint to be compared with.
    private struct Known {
        var fingerprint: String
        var snapshot: PullRequestSnapshot
        var readAt: Date
    }

    private let window: Duration
    private let maxAge: TimeInterval
    private let now: @Sendable () -> Date
    private let send: Send
    private var waiting: [String: [Waiting]] = [:]
    /// By account token, then `owner/repo#number` (lowercased).
    private var known: [String: [String: Known]] = [:]
    /// Pull requests answered from their fingerprint, without a full read.
    private(set) var skippedFullReads = 0

    /// - Parameters:
    ///   - window: how long the first read waits for others to join it.
    ///   - maxAge: how long a full read may answer for an unchanged fingerprint before it is read in full again.
    init(window: Duration = .seconds(1), maxAge: TimeInterval = 600, now: @escaping @Sendable () -> Date = { Date() },
         send: @escaping Send) {
        self.window = window
        self.maxAge = maxAge
        self.now = now
        self.send = send
    }

    /// One pull request's snapshot, read together with the others asked for within `window` with the same token.
    func snapshot(repo: String, number: Int, token: String) async -> Answer {
        await withCheckedContinuation { reply in
            let first = waiting[token, default: []].isEmpty
            waiting[token, default: []].append(Waiting(repo: repo, number: number, reply: reply))
            guard first else { return }
            Task { await self.flush(token: token, after: window) }
        }
    }

    private static func key(_ repo: String, _ number: Int) -> String { repo.lowercased() + "#\(number)" }

    private func flush(token: String, after delay: Duration) async {
        try? await Task.sleep(for: delay)
        let all = waiting.removeValue(forKey: token) ?? []
        // The same pull request asked twice in one window (a badge and a watch) is read once.
        var order: [String] = []
        var groups: [String: [Waiting]] = [:]
        for item in all {
            let key = Self.key(item.repo, item.number)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        let chunks = stride(from: 0, to: order.count, by: GitHubPullRequestSnapshotQuery.batchLimit).map {
            Array(order[$0..<min($0 + GitHubPullRequestSnapshotQuery.batchLimit, order.count)])
        }
        await withTaskGroup(of: Void.self) { group in
            for chunk in chunks {
                let items = chunk.compactMap { groups[$0]?.first }.map { (repo: $0.repo, number: $0.number) }
                let replies = chunk.map { groups[$0] ?? [] }
                group.addTask {
                    let answers = await self.read(items, token: token)
                    for (index, waiting) in replies.enumerated() {
                        for item in waiting { item.reply.resume(returning: answers[index]) }
                    }
                }
            }
        }
    }

    private func read(_ items: [(repo: String, number: Int)], token: String) async -> [Answer] {
        let started = now()
        let keys = items.map { Self.key($0.repo, $0.number) }
        let fresh: [Known?] = keys.map { key in
            guard let old = known[token]?[key], started.timeIntervalSince(old.readAt) < maxAge else { return nil }
            return old
        }
        var answers = [Answer?](repeating: nil, count: items.count)
        // Fingerprints only pay off when there is something to compare them with. A failed fingerprint request is no
        // answer: everything is read in full below, which says whether GitHub is reachable at all.
        if fresh.contains(where: { $0 != nil }), let body = GitHubPullRequestSnapshotQuery.fingerprintBody(items),
           let root = await send(body, token), root["data"] is [String: Any] {
            let prints = GitHubPullRequestSnapshotQuery.parseFingerprints(root, count: items.count)
            for index in items.indices {
                guard let old = fresh[index], let print = prints[index], print == old.fingerprint else { continue }
                answers[index] = .snapshot(old.snapshot)
                skippedFullReads += 1
            }
        }
        let rest = items.indices.filter { answers[$0] == nil }
        guard !rest.isEmpty else { return answers.map { $0 ?? .failed } }
        let restItems = rest.map { items[$0] }
        guard let body = GitHubPullRequestSnapshotQuery.batchBody(restItems),
              let root = await send(body, token), root["data"] is [String: Any] else {
            return answers.map { $0 ?? .failed }
        }
        let parsed = GitHubPullRequestSnapshotQuery.parseBatchWithFingerprints(root, count: restItems.count)
        for (offset, index) in rest.enumerated() {
            guard let found = parsed[offset] else {
                answers[index] = .missing
                known[token]?[keys[index]] = nil
                continue
            }
            answers[index] = .snapshot(found.snapshot)
            if let print = found.fingerprint {
                known[token, default: [:]][keys[index]] = Known(fingerprint: print, snapshot: found.snapshot, readAt: started)
            } else {
                known[token]?[keys[index]] = nil
            }
        }
        return answers.map { $0 ?? .failed }
    }
}
