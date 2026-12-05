import Foundation
import WidgetKit

// What the phone does beyond sessions and chats: pull requests (docs/COMPANION.md, "Pull requests"), snoozing to a moment,
// what other apps share (`ShareQueue`), the share sheet's choices (`ShareTargets`) and the usage widget (`UsageSnapshot`).

extension CompanionClient {
    // MARK: Pull requests

    /// Takes in what an answer says of pull requests: the Mac's list, a session's linked ones, or one in full.
    func takePulls(_ response: CompanionResponse, for request: CompanionRequest) {
        let now = Date()
        var changed = false
        if let list = response.pulls, request.op == .pulls {
            if let session = request.session {
                if linkedPulls[session] != list {
                    linkedPulls[session] = list
                    pullCache.record(linked: list, session: session)
                    changed = true
                }
            } else {
                if pulls != list { pulls = list }
                pullsAt = now
                pullCache.record(list: list, at: now)
                changed = true
            }
        }
        if let detail = response.pull {
            if pullDetails[detail.url] != detail { pullDetails[detail.url] = detail }
            pullCache.record(detail, at: now)
            changed = true
        }
        if changed, let id = activeMacID { PullCacheStore.save(pullCache, mac: id) }
    }

    /// The Mac's pull request list (Agents › Pull requests).
    func loadPulls() async {
        guard can(CompanionFeature.pullRequests) else { return }
        await perform(CompanionRequest(op: .pulls), quiet: true)
    }

    /// The Mac's issue list (Agents › Issues).
    func loadIssues() async {
        guard can(CompanionFeature.issues) else { return }
        await perform(CompanionRequest(op: .issues), quiet: true)
    }

    /// The pull requests linked to a session.
    func loadLinkedPulls(_ session: String) async {
        guard can(CompanionFeature.pullRequests) else { return }
        await perform(CompanionRequest(op: .pulls, session: session), quiet: true)
    }

    /// One pull request in full; the cached copy shows meanwhile.
    func loadPull(_ url: String) async {
        guard can(CompanionFeature.pullRequests) else { return }
        await perform(CompanionRequest(op: .pull, item: url), quiet: true)
    }

    /// When the cached copy of a pull request was read, for "as of HH:mm" while the Mac is away.
    func pullReadAt(_ url: String) -> Date? {
        pullCache.detail(url).map { Date(timeIntervalSince1970: $0.at) }
    }

    /// A review, a viewed mark or a merge, through the Mac: never through the outbox, since each means something only
    /// now. True when the Mac did it; the reason is in `notice` otherwise.
    @discardableResult
    func actOnPull(_ url: String, _ action: CompanionPullAction) async -> Bool {
        guard can(CompanionFeature.pullRequests), action.isValid else { return false }
        guard let response = await perform(CompanionRequest(op: .pullAct, item: url, pullAction: action)) else { return false }
        if action.kind == .merge {
            await loadPulls()
            notice = String(localized: "Merged.")
        } else if response.ok, [.close, .reopen, .ready, .draft].contains(action.kind) {
            // The row's state changed too.
            await loadPulls()
        }
        return response.ok
    }

    /// Whether the Mac takes `kind` for this pull request now (`PullDetailDigest.actions`, `CompanionFeature.pullActions`).
    func pullAllows(_ detail: PullDetailDigest, _ kind: CompanionPullAction.Kind) -> Bool {
        can(CompanionFeature.pullActions) && (detail.actions ?? []).contains(kind.rawValue)
    }

    // MARK: Notification settings

    /// The Mac's notification settings for its phones (`CompanionFeature.notifySettings`).
    func loadNotify() async {
        guard can(CompanionFeature.notifySettings) else { return }
        await perform(CompanionRequest(op: .notifySettings), quiet: true)
    }

    /// Changes them on the Mac (for every paired phone); the Mac's answer replaces what shows. Needs `operate`.
    @discardableResult
    func setNotify(_ settings: CompanionNotifySettings) async -> Bool {
        guard can(CompanionFeature.notifySettings), allows(.operate), settings.isValid else { return false }
        if Self.isDemo { notify = settings; return true }
        var request = CompanionRequest(op: .notifySet)
        request.notify = settings
        return await perform(request)?.ok ?? false
    }

    // MARK: Demo pull requests

    /// The demo's pull requests as the Mac would send them with `pullActions`: labels, checks, a conversation.
    func loadPullDemo(now: Double) {
        if pulls.count >= 2 {
            pulls[0].labels = ["bug", "relay"]
            pulls[0].labelColors = ["bug": "d73a4a", "relay": "0e8a16"]
            pulls[0].created = now - 86400 * 2
            pulls[0].comments = 3
            pulls[0].checksPassed = 12
            pulls[0].checksTotal = 12
            pulls[1].labels = ["feature"]
            pulls[1].labelColors = ["feature": "a2eeef"]
            pulls[1].created = now - 3600 * 5
            pulls[1].checksPassed = 8
            pulls[1].checksTotal = 11
        }
        pulls += [
            PullDigest(url: "https://github.com/example/site/pull/88", repo: "example/site", number: 88,
                       title: "Download buttons side by side", author: "you", state: "open", ci: "failing", review: "changesRequested",
                       conflict: false, additions: 31, deletions: 9, updated: now - 7200, group: "mine",
                       headBranch: "site/downloads", baseBranch: "main", labels: ["website"], created: now - 86400 * 4,
                       comments: 5, checksPassed: 3, checksTotal: 5),
            PullDigest(url: "https://github.com/example/nook/pull/1399", repo: "example/nook", number: 1399,
                       title: "Faster session search", author: "jan", state: "merged", ci: "passing", review: "approved",
                       conflict: false, additions: 120, deletions: 80, updated: now - 86400 * 3, group: "watched",
                       headBranch: "perf/search", baseBranch: "main", created: now - 86400 * 9),
        ]
        guard let first = pulls.first else { return }
        var detail = PullDetailDigest(
            url: first.url, repo: first.repo, number: first.number, title: first.title,
            body: "The relay waited up to five minutes after the Mac woke. This resets the backoff on wake.",
            author: first.author, state: first.state, baseBranch: "main", headBranch: "fix/relay", headSHA: "abc1234",
            additions: 48, deletions: 12, changedFiles: 2, updated: first.updated,
            checks: [.init(name: "build", outcome: "passing", detail: "success"), .init(name: "tests", outcome: "failing", detail: "failure")],
            files: [
                .init(path: "Services/Relay.swift", status: "modified", additions: 40, deletions: 10,
                      patch: "@@ -38,6 +38,9 @@ final class Relay {\n     func wake() {\n-        retry.wait()\n+        retry.reset()\n+        connect()\n     }\n", truncated: false,
                      viewed: "viewed"),
                .init(path: "Tests/RelayTests.swift", status: "modified", additions: 8, deletions: 2,
                      patch: "@@ -10,4 +10,10 @@\n+    func testWakeResetsBackoff() {\n+        relay.wake()\n+        XCTAssertEqual(relay.retry.delay, 1)\n+    }\n", truncated: false,
                      viewed: "unviewed"),
            ], verdicts: [.init(author: "anna", approved: true)], methods: ["squash", "merge"], blocker: nil,
            verdictsAllowed: true, lineComments: true, fetched: now)
        detail.reviewers = ["jan"]
        detail.assignees = ["you"]
        detail.labels = first.labels
        detail.labelColors = first.labelColors
        detail.milestone = "2.4"
        detail.issues = [.init(repo: "example/nook", number: 1400, title: "Relay slow after sleep", open: true, url: nil)]
        detail.behind = true
        detail.created = first.created
        detail.actions = ["note", "draft", "updateBranch", "rebaseBranch", "autoMergeOn", "rerunFailed", "close", "reply", "resolve", "unresolve"]
        detail.conversation = [
            .init(id: "comment-1", author: "anna", body: "Looks good, one question on the timer.", date: now - 4000, verdict: nil),
            .init(id: "review-2", author: "anna", body: "", date: now - 3000, verdict: "APPROVED"),
        ]
        detail.threads = [
            .init(id: "line-10", path: "Services/Relay.swift", line: 42, resolved: false, outdated: false, canReply: true, canResolve: true,
                  comments: [.init(id: "line-10", author: "anna", body: "Should this also reset on network change?", date: now - 3900, verdict: nil),
                             .init(id: "line-11", author: "you", body: "Good idea, added.", date: now - 3500, verdict: nil)]),
        ]
        pullDetails[first.url] = detail
        notify = CompanionNotifySettings(enabled: true, kinds: ["approval", "question", "failed"], onlyWhenAway: true, includeTitle: false,
                                         quietFrom: 22, quietTo: 7, quietAllowsUrgent: true, registered: true, canSend: true)
    }

    /// Starts a session on the Mac that works on this pull request, in a worktree of its own; the new session's id.
    func workOnPull(_ work: PullWorkRequest) async -> String? {
        guard can(CompanionFeature.pullRequests) else { return nil }
        return await perform(CompanionRequest(op: .pullWork, pullWork: work))?.created
    }

    // MARK: Snooze

    /// Snoozes a session until a moment you picked (`SessionAction.snoozeUntil`).
    func snooze(_ session: SessionDigest, until date: Date) async {
        await manage(session, .snoozeUntil, text: CompanionSnooze.text(date))
    }

    // MARK: Shares from other apps

    /// Takes what the share sheet left for the active Mac into its outbox (or says what waited too long), then sends it.
    func takeShares() {
        guard let mac = activeMacID else { return }
        var taken: (ready: [SharedItem], expired: [SharedItem]) = ([], [])
        let paired = Set(macs.map(\.id))
        AppGroup.update(AppGroup.shareQueue, empty: ShareQueue()) { queue in
            queue.keep(macs: paired)
            taken = queue.take(for: mac, now: Date())
        }
        guard !taken.ready.isEmpty || !taken.expired.isEmpty else { return }
        var kept = 0
        for item in taken.ready {
            guard let request = item.request() else { continue }
            if enqueueShared(request, sharedAt: Date(timeIntervalSince1970: item.created)) { kept += 1 }
        }
        if !taken.expired.isEmpty {
            notice = String(localized: "What you shared waited too long for your Mac and was not sent.")
        } else if kept < taken.ready.count {
            notice = String(localized: "Some of what you shared could not wait for your Mac: the queue is full.")
        }
        if kept > 0, phase == .connected { Task { await drainOutbox() } }
    }

    /// What the share sheet may offer for the active Mac, written when it changed.
    func writeShareTargets() {
        guard let mac = activeMacID else { return }
        let targets = ShareTargets(mac: mac, macName: macName, sessions: ShareTargets.sessions(sessions),
                                   launch: launchOptions, canStart: can(CompanionFeature.start) && allows(.operate),
                                   canSend: allows(.operate),
                                   canAsk: can(CompanionFeature.chat) && allows(.nookChat),
                                   canAttach: can(CompanionFeature.attachments) && allows(.operate),
                                   canImages: can(CompanionFeature.images) && allows(.operate), updated: 0)
        guard targets != ShareTargetsCache.last else { return }
        ShareTargetsCache.last = targets
        var stamped = targets
        stamped.updated = Date().timeIntervalSince1970
        AppGroup.write(stamped, AppGroup.shareTargets)
    }

    // MARK: The usage widget

    /// Asks the Mac for the plan limits now and then (at most every ten minutes), for the usage widget.
    func refreshUsage() async {
        guard phase == .connected, can(CompanionFeature.usage), allows(.read) else { return }
        if let asked = usageAskedAt, Date().timeIntervalSince(asked) < 600 { return }
        usageAskedAt = Date()
        await perform(CompanionRequest(op: .usage, item: "today"), quiet: true)
    }

    /// The limits the Mac reported, kept for the widget, which is told to look again only when they changed.
    func keepUsage(_ accounts: [UsageDigest.Account]) {
        let snapshot = UsageSnapshot(macName: macName, accounts: accounts.map { account in
            UsageSnapshot.Account(id: account.id, agent: account.agent, account: account.account,
                                  limits: account.limits.map { .init(label: $0.label, percent: $0.percent, resetsAt: $0.resetsAt) })
        }, taken: Date().timeIntervalSince1970)
        let previous = AppGroup.read(UsageSnapshot.fileName, as: UsageSnapshot.self)
        AppGroup.write(snapshot, UsageSnapshot.fileName)
        // Also once the numbers it shows are an hour old, so it does not turn "as of" while they are current.
        if previous?.accounts != snapshot.accounts || previous?.macName != snapshot.macName
            || snapshot.taken - (previous?.taken ?? 0) > 3600 {
            WidgetCenter.shared.reloadTimelines(ofKind: UsageWidgetKind.kind)
        }
    }

    // MARK: The agent activity widget

    /// The agents the Live Activity follows, kept for the Agent activity widget, which is told to look again when they
    /// changed, or when what it shows is getting old (so it does not read as out of date while the app is open).
    func keepAgentActivity(_ list: [SessionDigest], now: Date) {
        let snapshot = AgentActivitySnapshot(macName: macName, snapshots: list.map { (LiveActivitySnapshot(digest: $0), $0.updated) },
                                             taken: now)
        let previous = AppGroup.read(AgentActivitySnapshot.fileName, as: AgentActivitySnapshot.self)
        let aging = snapshot.taken - (previous?.taken ?? 0) > AgentActivitySnapshot.staleAfter / 2
        guard !snapshot.sameAgents(as: previous) || aging else { return }
        AppGroup.write(snapshot, AgentActivitySnapshot.fileName)
        WidgetCenter.shared.reloadTimelines(ofKind: AgentActivityWidgetKind.kind)
    }

    // MARK: Older sessions and search

    /// A session by its id: from the live list, else from the older ones or a search.
    func session(_ id: String) -> SessionDigest? {
        sessions.first { $0.id == id } ?? olderSessions.first { $0.id == id } ?? foundSessions.first { $0.id == id }
    }

    /// Opens a session from another one's lineage (`SessionDigest.lineage`): a sub-thread, side chat or parent the live list
    /// leaves out is asked for by its id first (`history` with `items`), so it opens like any other.
    func openRelated(_ id: String) async {
        if session(id) == nil, can(CompanionFeature.history) {
            var request = CompanionRequest(op: .history)
            request.items = [id]
            if let found = await perform(request, quiet: true)?.sessions, !found.isEmpty {
                olderSessions = CompanionHistory.merge(live: sessions, older: olderSessions + found)
            }
        }
        openSession = id
    }

    /// The next page of sessions older than the live list (`CompanionOp.history`).
    func loadOlderSessions() async {
        guard can(CompanionFeature.history), !olderEnded else { return }
        let cursor = olderCursor
        guard let response = await perform(CompanionRequest(op: .history, item: cursor), quiet: true),
              cursor == olderCursor else { return }
        olderSessions = CompanionHistory.merge(live: sessions, older: olderSessions + (response.sessions ?? []))
        olderCursor = response.cursor
        olderEnded = response.cursor == nil
    }

    /// Sessions on the Mac that match `query`, the older ones included (`CompanionOp.history` with words); `more` asks
    /// for the next page of the same search. Words that changed meanwhile win: an answer to older words is dropped.
    func searchSessions(_ query: String, more: Bool = false) async {
        let words = CompanionHistory.clean(query)
        guard can(CompanionFeature.history), !words.isEmpty else {
            foundSessions = []
            foundCursor = nil
            foundQuery = ""
            return
        }
        if more, words != foundQuery || foundCursor == nil { return }
        let cursor = more ? foundCursor : nil
        guard let response = await perform(CompanionRequest(op: .history, item: cursor, text: words), quiet: true),
              !Task.isCancelled, more ? words == foundQuery : true else { return }
        foundSessions = (more ? foundSessions : []) + (response.sessions ?? [])
        foundCursor = response.cursor
        foundQuery = words
    }

    // MARK: File previews

    /// A file of a session's folder on the phone, fetched in pieces (`CompanionOp.fileData`), to open with Quick Look:
    /// its place in the app's temporary folder, or nil when it could not be fetched. `progress` hears 0…1 as it comes.
    /// Only the last preview is kept; the system clears the folder too.
    func fetchFile(_ sessionID: String, path: String, progress: (Double) -> Void) async -> URL? {
        guard can(CompanionFeature.filePreview) else { return nil }
        var assembly = FileAssembly()
        repeat {
            guard !Task.isCancelled,
                  let chunk = await perform(CompanionRequest(op: .fileData, session: sessionID, item: path,
                                                             text: String(assembly.nextOffset)), quiet: true)?.fileChunk,
                  chunk.path == path, (try? assembly.take(chunk)) != nil else { return nil }
            progress(assembly.total.map { $0 == 0 ? 1 : Double(assembly.nextOffset) / Double($0) } ?? 0)
        } while !assembly.complete
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Previews", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let name = path.split(separator: "/").last.map(String.init) ?? "file"
        let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try assembly.data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            return nil
        }
    }
}

/// The last share targets written, so an unchanged list is not written again with every update of the sessions.
@MainActor
enum ShareTargetsCache {
    static var last: ShareTargets?
}
