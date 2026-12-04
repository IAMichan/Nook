import Foundation

/// One pull request opened in Nook (see PullRequestDetailView): what it shows, and how it stays current.
///
/// Opening is quick because the page never waits for everything: the summary (the pull request, its repository and the
/// checks of its head) shows as soon as it is in, the timeline, commits and files follow. Every pull request read while
/// Nook runs is kept, so opening it again shows it at once and refreshes underneath; one under the pointer in the list
/// is read ahead (`prefetch`), and a click while that read runs shows its summary as soon as it is in. After every read of
/// the list, the few you are most likely to open are read ahead too (`warm`, see `PullRequestDetailWarmup`), also while
/// the panel is closed, so most pages are there before you ask. While open, the
/// summary is read again every 15 seconds while checks run or GitHub is still working out mergeability, else every 30;
/// the activity only when the summary says something changed.
@MainActor
final class PullRequestDetailModel: ObservableObject {
    let accountID: String
    let item: PullRequestItem

    @Published private(set) var detail: PullRequestDetail?
    @Published private(set) var error: String?
    /// Whether a read runs and when the shown summary was read, published apart from the page: every poll sets both,
    /// also when nothing changed, and on the model itself that drew the whole open tab again three times a poll. Only
    /// the top bar's ⋯ menu shows them.
    let status = PullRequestFetchStatus()
    private(set) var loading: Bool {
        get { status.loading }
        set { if status.loading != newValue { status.loading = newValue } }
    }
    private(set) var fetchedAt: Date? {
        get { status.fetchedAt }
        set { status.fetchedAt = newValue }
    }
    /// Set while a merge runs, so a refresh does not read the pull request halfway through it.
    var paused = false

    /// Merged from this page: GitHub's answer already said so, so a read that started before the merge (or reads a
    /// replica that has not caught up) cannot turn it back to open.
    private var mergedHere = false
    /// A refresh was asked for while one ran: it runs again right after.
    private var again = false
    private var againActivity = false
    /// Callers of `reload` waiting for the read that runs to end, again included.
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var activityKey: String?
    private var activityAt = Date.distantPast

    private var key: String { Self.key(accountID, item.id) }
    /// The forge when it is not GitHub.
    private var forge: PullRequestForgeClient? { PullRequestForges.client(account: accountID, path: item.repo) }

    init(accountID: String, item: PullRequestItem) {
        self.accountID = accountID
        self.item = item
        if let cached = Self.cache[Self.key(accountID, item.id)] {
            detail = cached.detail
            fetchedAt = cached.at
            activityKey = Self.activityKey(cached.detail)
            activityAt = cached.detail.activityLoaded ? cached.at : .distantPast
        }
    }

    // MARK: Staying current

    /// Reads the pull request while the page is open; ends when the task that runs it is cancelled.
    func run() async {
        // Read ahead from the list: show its summary as soon as that is in, rather than when the files are too.
        if let pending = Self.prefetching[key] {
            await pending.summary.value
            adoptCache()
            await pending.done.value
            adoptCache()
        }
        // What the tray above the composer, a watch or the branch sync read since: the page follows it at once.
        let following = Task { [weak self] in await self?.followSharedStatus() }
        defer { following.cancel() }
        let recent = fetchedAt.map { Date().timeIntervalSince($0) < 10 } ?? false
        if !recent || detail?.activityLoaded != true { await refresh() }
        // GitHub works out mergeability after the first ask: look again once it has.
        if let detail, detail.isOpen, detail.mergeable == nil {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { await refresh() }
        }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            if !Task.isCancelled, !paused { await refresh() }
        }
    }

    /// Reads the page again when the status every place shares (`PullRequestStatusStore`) says something the page does not
    /// show yet: the checks finished, or it merged. Otherwise the page kept its older read until its next poll, up to
    /// half a minute after the tray above the composer already knew; with a refresh it showed the right answer at once.
    /// A page read less than five seconds ago waits for that read, so two ways of reading the checks never ping-pong.
    private func followSharedStatus() async {
        let store = PullRequestStatusStore.shared
        guard let url = item.url ?? URL(string: "https://github.com/\(item.repo)/pull/\(item.number)") else { return }
        for await _ in store.$statuses.values {
            guard !Task.isCancelled else { return }
            guard let status = store.status(url), let detail, !paused,
                  status.differs(from: detail),
                  Date().timeIntervalSince(fetchedAt ?? .distantPast) >= 5 else { continue }
            await refresh()
        }
    }

    /// How long until the next look: sooner while something is about to change.
    private var interval: TimeInterval {
        guard let detail else { return 15 }
        guard detail.isOpen else { return 120 }
        let busy = detail.mergeable == nil || detail.checks.contains { $0.outcome == .pending }
        return busy ? 15 : 30
    }

    /// Reads the summary, and the activity too when it is missing, `activity` asks for it, two minutes passed, or the
    /// summary shows a change (a push, a comment, a review, a label). Returns at once while a read is running, after
    /// asking it to go again.
    func refresh(activity: Bool = false) async {
        guard !loading else {
            again = true
            againActivity = againActivity || activity
            return
        }
        let forge = forge
        let token = forge == nil ? GitHubPullRequestDetail.token(accountID: accountID) : ""
        guard let token else {
            if detail == nil { error = tr("agents.pr.noToken") }
            return
        }
        loading = true
        defer {
            loading = false
            let done = waiters
            waiters = []
            for waiter in done { waiter.resume() }
        }
        var forceActivity = activity
        repeat {
            again = false
            forceActivity = forceActivity || againActivity
            againActivity = false
            let repo = item.repo, number = item.number, counts = detail
            // Started next to the summary when it is needed anyway, so a first open costs one round less.
            var activityTask: Task<PullRequestActivity, Never>? = nil
            if forceActivity || detail?.activityLoaded != true || Date().timeIntervalSince(activityAt) > 120 {
                activityTask = Self.readActivity(repo: repo, number: number, token: token, counts: counts, forge: forge)
            }
            do {
                // Not tied to the page: leaving the pull request halfway must not end the read as a failed one.
                let started = Date()
                let fresh = try await Task {
                    if let forge { return try await forge.summary(number: number) }
                    return try await GitHubPullRequestDetail.summary(repo: repo, number: number, token: token)
                }.value
                show(fresh.keepingActivity(of: detail).keepingConflict(of: detail ?? Self.cache[key]?.detail), readAt: started)
                error = nil
                let changed = Self.activityKey(fresh) != activityKey
                if activityTask == nil, changed {
                    activityTask = Self.readActivity(repo: repo, number: number, token: token, counts: fresh, forge: forge)
                }
                if let activityTask {
                    let activity = await activityTask.value
                    if var shown = detail {
                        shown.apply(activity)
                        show(shown, readAt: started)
                    }
                    activityKey = Self.activityKey(fresh)
                    activityAt = Date()
                }
            } catch {
                activityTask?.cancel()
                // A failed refresh keeps what was shown, quietly: the next one is never far away.
                if detail == nil { self.error = error.localizedDescription }
            }
            forceActivity = false
        } while again && !Task.isCancelled
    }

    /// A refresh that returns only once a read that started after the call is shown, also while a poll runs: after a
    /// refused merge the page must show GitHub's head now, not the one the poll began with.
    func reload() async {
        guard loading else { return await refresh(activity: true) }
        again = true
        againActivity = true
        await withCheckedContinuation { waiters.append($0) }
    }

    /// The merge went through: shows it here, in the list and on the agent rows at once.
    func markMerged() {
        mergedHere = true
        guard var shown = detail else { return }
        shown.state = .merged
        show(shown)
        PullRequestStore.shared.markMerged(shown.id)
        PullRequestSync.shared.markMerged(repository: shown.repo, number: shown.number)
    }

    /// GitHub's answer to an action from this page: shows here, in the list and on the agent rows at once.
    func apply(_ reply: PullRequestActionReply) {
        guard var shown = detail else { return }
        reply.apply(to: &shown)
        show(shown)
        if let state = reply.linkState { PullRequestSync.shared.mark(repository: shown.repo, number: shown.number, state: state) }
    }

    /// `readAt`: when the read began, so the shared status orders it among the other reads (`PullRequestStatusStore`).
    private func show(_ fresh: PullRequestDetail, readAt: Date = Date()) {
        var fresh = fresh
        if mergedHere, fresh.isOpen { fresh.state = .merged }
        if fresh != detail { detail = fresh }
        fetchedAt = Date()
        Self.remember(fresh, key: key)
        PullRequestStore.shared.update(with: fresh)
        PullRequestStatusStore.shared.record(fresh, at: readAt)
    }

    private func adoptCache() {
        guard let cached = Self.cache[key], cached.at > (fetchedAt ?? .distantPast) else { return }
        detail = cached.detail
        fetchedAt = cached.at
        activityKey = Self.activityKey(cached.detail)
        if cached.detail.activityLoaded { activityAt = cached.at }
    }

    // MARK: Kept between visits

    private struct Cached {
        let detail: PullRequestDetail
        let at: Date
    }

    private static var cache: [String: Cached] = [:]
    private static var prefetching: [String: Prefetch] = [:]

    /// A read ahead: `summary` ends once the summary is kept (what a page opened meanwhile shows first), `done` once
    /// the activity is too.
    private struct Prefetch {
        let summary: Task<Void, Never>
        let done: Task<Void, Never>
    }
    /// Enough for a morning of reviews; the oldest go first.
    private static let cacheLimit = 40

    nonisolated private static func key(_ account: String, _ id: String) -> String { account + " " + id }

    /// What changes when the timeline, the commits or the files may have: the last update, the head, the state.
    private static func activityKey(_ detail: PullRequestDetail) -> String {
        "\(detail.updated?.timeIntervalSince1970 ?? 0)|\(detail.headSHA)|\(detail.state.rawValue)"
    }

    private static func readActivity(repo: String, number: Int, token: String, counts: PullRequestDetail?,
                                      forge: PullRequestForgeClient?) -> Task<PullRequestActivity, Never> {
        Task.detached(priority: .userInitiated) {
            if let forge { return await forge.activityWithViewed(number: number) }
            return await GitHubPullRequestDetail.loadActivity(repo: repo, number: number, token: token, counts: counts)
        }
    }

    private static func remember(_ detail: PullRequestDetail, key: String) {
        cache[key] = Cached(detail: detail, at: Date())
        guard cache.count > cacheLimit else { return }
        let oldest = cache.sorted { $0.value.at < $1.value.at }.prefix(cache.count - cacheLimit).map(\.key)
        for key in oldest { cache[key] = nil }
    }

    /// Reads a pull request ahead, while the pointer rests on its row, so a click shows it at once. Nothing happens
    /// when it was read in the last minute or is being read already.
    static func prefetch(accountID: String, item: PullRequestItem, priority: TaskPriority = .userInitiated) {
        let entry = Self.key(accountID, item.id)
        if prefetching[entry] != nil { return }
        if let cached = cache[entry], Date().timeIntervalSince(cached.at) < 60 { return }
        let forge = PullRequestForges.client(account: accountID, path: item.repo)
        guard let token = forge == nil ? GitHubPullRequestDetail.token(accountID: accountID) : "" else { return }
        let repo = item.repo, number = item.number, started = Date()
        // Both at once, as on a page; the summary is kept the moment it lands, so a click meanwhile shows it.
        let activity = Task.detached(priority: priority) {
            if let forge { return await forge.activityWithViewed(number: number) }
            return await GitHubPullRequestDetail.loadActivity(repo: repo, number: number, token: token, counts: nil)
        }
        let summary = Task { () -> (detail: PullRequestDetail, at: Date)? in
            let read = await Task.detached(priority: priority) {
                if let forge { return try? await forge.summary(number: number) }
                return try? await GitHubPullRequestDetail.summary(repo: repo, number: number, token: token)
            }.value
            // An open page may have read it meanwhile; its read is newer.
            guard let read, (cache[entry]?.at ?? .distantPast) < started else { return nil }
            let kept = read.keepingActivity(of: cache[entry]?.detail).keepingConflict(of: cache[entry]?.detail)
            remember(kept, key: entry)
            PullRequestStore.shared.update(with: kept)
            // A fresh read like any other: the tray above the composer and the row badges show it too.
            PullRequestStatusStore.shared.record(kept, at: started)
            return (kept, cache[entry]?.at ?? started)
        }
        let done = Task {
            guard let kept = await summary.value else {
                activity.cancel()
                prefetching[entry] = nil
                return
            }
            var full = kept.detail
            full.apply(await activity.value)
            if (cache[entry]?.at ?? .distantPast) <= kept.at {
                remember(full, key: entry)
                PullRequestStore.shared.update(with: full)
            }
            prefetching[entry] = nil
        }
        prefetching[entry] = Prefetch(summary: Task { _ = await summary.value }, done: done)
    }

    /// The pull request with its timeline, for a row's comments card: what is kept when it was read in the last
    /// minute, else read ahead and waited for. Nil when it cannot be read.
    static func withActivity(accountID: String, item: PullRequestItem) async -> PullRequestDetail? {
        let entry = Self.key(accountID, item.id)
        prefetch(accountID: accountID, item: item)
        await prefetching[entry]?.done.value
        guard let detail = cache[entry]?.detail, detail.activityLoaded else { return nil }
        return detail
    }
}

extension PullRequestDetailModel {
    /// The read-ahead after a list read, one pull request at a time so it never competes with what you are doing.
    private static var warming: Task<Void, Never>?

    /// Reads ahead the pull requests `PullRequestDetailWarmup` picks from the list; returns at once while a pass runs.
    static func warm(accounts: [AccountPullRequests]) {
        guard warming == nil else { return }
        let kept = cache.mapValues { PullRequestDetailWarmup.Seen(updated: $0.detail.updated, at: $0.at) }
        let picks = PullRequestDetailWarmup.picks(accounts: accounts, seen: { account, id in kept[key(account, id)] },
                                                  now: Date(), plan: EnergyMonitor.shared.plan)
        guard !picks.isEmpty else { return }
        warming = Task {
            for pick in picks {
                if Task.isCancelled { break }
                let signals = EnergyMonitor.shared.signals
                if signals.idle { break }
                prefetch(accountID: pick.accountID, item: pick.item, priority: .utility)
                await prefetching[key(pick.accountID, pick.item.id)]?.done.value
            }
            warming = nil
        }
    }
}

/// Whether a pull request page reads GitHub now, and when it last did (see `PullRequestDetailModel.status`).
@MainActor
final class PullRequestFetchStatus: ObservableObject {
    @Published var loading = false
    @Published var fetchedAt: Date?
}
