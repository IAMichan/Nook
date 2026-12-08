import Foundation

// The rows of the Agents list, worked out from the sessions Nook runs, the ones it only sees and the earlier ones. Moved
// out of `AgentsTab`, so the auto-settle rules and the pull request sync (`SessionTidier`) see the same rows while no list
// is on screen: the main window closed, the notch off, or another tab open.

/// The list's rows: what works or waits, the earlier sessions, and the conversations that are busy (which cannot
/// stay marked as finished). Worked out by `AgentsTab` for what it draws, and by `SessionTidier` while no list is on screen.
struct AgentListEntries {
    let running: [AgentListItem]
    let earlier: [AgentListItem]
    let busyKeys: Set<String>
    /// The sub-threads that live inside their parent's view instead of as rows (`SubThreadListing`), each with the
    /// row that stands in for it while it is open.
    var standIn: [String: String] = [:]

    /// The row for `id`: its own, or for a sub-thread its nearest listed ancestor's.
    func rowID(_ id: String) -> String { standIn[id] ?? id }
}


@MainActor
extension AppModel {
    /// The running and earlier sessions the list builds its rows from, as `AgentsTab` picks them: a process Nook only sees
    /// when its conversation can be read, earlier sessions of connected accounts only, at most sixty of them.
    func agentListSources() -> (live: [AgentSession], past: [PastSession], transcripts: [String: PastSession]) {
        let lists: (transcripts: [String: PastSession], past: [PastSession]) = demoMode
            ? (transcripts: [:], past: []) : detectedTranscriptsAndPast()
        let live = agentSessions.filter { demoMode || !$0.isDetected || lists.transcripts[$0.id] != nil }
        let connected = Set(profiles.all.filter(isConnected).map(\.id))
        let past = demoMode ? [] : Array(lists.past.lazy
            .filter { self.profile(for: $0).map { connected.contains($0.id) } ?? false }.prefix(60))
        return (live, past, lists.transcripts)
    }

    /// The list's rows; `selected` is the open session, which never reads as unseen.
    ///
    /// Made again only when what they come from changed (`AgentListMemo.Key`): the panel redraws for much else (a chat
    /// that came in, the pointer, a click on a row), and making every row again each time held up the click that opens a
    /// session. Which finished rows read as unseen is worked out after (`AgentListEntries.seen`): opening a session marks
    /// it and the one you left as visited, and that must not make every row again.
    func agentListEntries(live: [AgentSession], past: [PastSession], transcripts: [String: PastSession],
                          selected: String) -> AgentListEntries {
        // The sessions in Nook on other computers (`NookMachineLinks`), driven over their live connection.
        let remote = demoMode ? [] : NookRemoteSession.all(states: NookMachineLinks.shared.states,
                                                           names: Dictionary(NookMachines.load().map { ($0.id, $0.name) },
                                                                             uniquingKeysWith: { a, _ in a }))
        let key = AgentListMemo.Key(
            runs: workspace.runs, live: live, past: past, transcripts: transcripts, remote: remote,
            approvals: workspace.approvals.mapValues(\.count), questions: workspace.questions.mapValues(\.count),
            subagentsWorking: workspace.subagentsWorking, idleCompacting: workspace.idleCompacting,
            regeneratingTitles: workspace.regeneratingTitles, demoMode: demoMode, generation: agentListGeneration,
            period: Int(Date().timeIntervalSince1970 / AgentListMemo.period))
        if let memo = agentListMemo, memo.key == key { return memo.entries.seen(selected: selected, demoMode: demoMode) }
        let entries = AgentListBuilder(app: self).entries(live: live, past: past, transcripts: transcripts, remote: remote)
        agentListMemo = AgentListMemo(key: key, entries: entries)
        return entries.seen(selected: selected, demoMode: demoMode)
    }

    /// All of it at once, for work that runs without the list (`SessionTidier`).
    func agentListEntries(selected: String) -> AgentListEntries {
        let sources = agentListSources()
        return agentListEntries(live: sources.live, past: sources.past, transcripts: sources.transcripts, selected: selected)
    }
}

/// The Agents list's rows with what they were made from (`AppModel.agentListEntries`).
struct AgentListMemo {
    struct Key: Equatable {
        let runs: [WorkspaceRun]
        let live: [AgentSession]
        let past: [PastSession]
        let transcripts: [String: PastSession]
        let remote: [NookRemoteSession]
        let approvals: [UUID: Int]
        let questions: [UUID: Int]
        let subagentsWorking: Set<UUID>
        let idleCompacting: Set<UUID>
        /// The sessions whose title is being written again (`WorkspaceManager.regeneratingTitles`).
        let regeneratingTitles: Set<UUID>
        let demoMode: Bool
        /// `AppModel.agentListGeneration`: history, accounts, settled marks and project names.
        let generation: Int
        /// What the rows read from the clock and from disk (a branch, how long a settled session stays) is read again
        /// at least this often.
        let period: Int
    }

    /// Seconds between two readings of the clock and the branches, at most.
    static let period: TimeInterval = 5

    let key: Key
    let entries: AgentListEntries
}

extension AgentListEntries {
    /// The rows as you have seen them: a row that finished (`AgentListItem.unseenSince`) reads as unseen when it finished
    /// after you last looked (`SessionVisits`), and never while it is the session you are looking at (`selected`).
    @MainActor
    func seen(selected: String, demoMode: Bool, visits: SessionVisits? = nil) -> AgentListEntries {
        let visits = visits ?? .shared
        func seen(_ items: [AgentListItem]) -> [AgentListItem] {
            items.map { item in
                guard let since = item.unseenSince else { return item }
                var item = item
                item.unseen = !demoMode && item.id != selected && visits.isUnseen(item.id, finished: since)
                return item
            }
        }
        return AgentListEntries(running: seen(running), earlier: seen(earlier), busyKeys: busyKeys, standIn: standIn)
    }
}

@MainActor
private struct AgentListBuilder {
    let app: AppModel
    /// The linked accounts, read once per list instead of once per row (`account(_:)`).
    let linked: [AgentProfile]

    init(app: AppModel) {
        self.app = app
        linked = app.linkedProfiles
    }

    func entries(live: [AgentSession], past: [PastSession], transcripts: [String: PastSession],
                 remote: [NookRemoteSession] = []) -> AgentListEntries {
        let runs = app.demoMode ? [] : WorkspaceRunsSection.recent(app.workspace)
        // How many models each first session of a comparison has: counted once per change of the sessions.
        let comparisons = app.workspace.tables.comparisons
        let all = runs.map { item($0, comparisons: comparisons) } + live.map { item($0, transcript: transcripts[$0.id]) }
        let busyKeys = Set(all.filter(\.isBusy).map(\.finishKey))
        let (shown, standIn) = Self.subThreadsUnderParents(all, runs: app.workspace.runs)
        let built = shown + remote.map(item)
        let earlier = past.map { item($0) }.filter { !busyKeys.contains($0.finishKey) }
        return AgentListEntries(running: sorted(built), earlier: earlier, busyKeys: busyKeys, standIn: standIn)
    }

    /// The list stays flat. A delegated task or side chat has no row while its parent has one (the parent's
    /// Lineage control lists it); the parent's row stands in for it while it is open, and shows the approval it waits for,
    /// and for a side chat its question too. A fork or a comparison keeps a row of its own, at the same level.
    private static func subThreadsUnderParents(_ items: [AgentListItem], runs: [WorkspaceRun])
        -> (items: [AgentListItem], standIn: [String: String]) {
        var links: [String: SubThreadLink] = [:]
        for run in runs {
            guard let parent = run.parentRunID, let relation = run.subThreadRelation else { continue }
            links["run:" + run.id.uuidString] = SubThreadLink(parent: "run:" + parent.uuidString, relation: relation)
        }
        let hidden = SubThreadListing.hidden(links, listed: Set(items.map(\.id)))
        var open: [String: SubThreadRequest] = [:]
        for item in items where links[item.id] != nil {
            if item.status == .waiting { open[item.id] = .approval } else if item.status == .input { open[item.id] = .question }
        }
        let flagged = SubThreadListing.requests(links, open: open)
        let shown = items.filter { !hidden.contains($0.id) }.map { item -> AgentListItem in
            var item = item
            // Flat: no row sits under another one.
            item.parentID = nil
            switch flagged[item.id] {
            case .approval?: item.status = .waiting
            case .question? where item.status != .waiting: item.status = .input
            default: break
            }
            return item
        }
        var standIn: [String: String] = [:]
        for id in hidden { standIn[id] = SubThreadListing.rowID(for: id, links: links, hidden: hidden) }
        return (shown, standIn)
    }

    /// Waiting for you first, then working, then the rest; newest first within each.
    private func sorted(_ items: [AgentListItem]) -> [AgentListItem] {
        func rank(_ status: AgentListItem.Status) -> Int {
            switch status {
            case .waiting: return 0
            case .input: return 1
            case .failed: return 2
            case .limited: return 3
            case .working: return 4
            case .idle: return 5
            case .finished: return 6
            }
        }
        return items.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element.status), rank(b.element.status))
            if ra != rb { return ra < rb }
            return a.offset < b.offset
        }.map(\.element)
    }

    private func account(_ profile: AgentProfile?) -> AccountTag? {
        AccountTag.badge(profile, app: app, linked: linked)
    }

    private func accountName(_ profile: AgentProfile?) -> String {
        guard !app.demoMode, let profile else { return "" }
        return AccountLabel.name(profile, app: app)
    }

    private func item(_ run: WorkspaceRun, comparisons: [UUID: Int]) -> AgentListItem {
        // One answer to "what does this need from you" (approval, question, limit, snooze), shared with the notch.
        let attention = app.workspace.attention(run, unseen: mayBeUnseen(run.updatedAt),
                                                includeSnooze: false)
        let status: AgentListItem.Status
        switch attention {
        case .approval: status = .waiting
        case .input: status = .input
        case .failed: status = .failed
        case .limited: status = .limited
        case .working: status = .working
        case .ready, .idle: status = .idle
        case .finished: status = .finished
        }
        return AgentListItem(
            id: "run:" + run.id.uuidString,
            folder: run.projectName,
            title: run.title,
            branch: run.branch ?? (run.isRemote ? nil : GitHead.branch(for: run.workingDirectory)),
            agent: run.provider.displayName,
            account: account(app.profile(for: run)),
            status: status,
            // Working also covers subagents that outlive their turn: without a running turn the badge counts from when the
            // turn ended, never from when the conversation was created (a chat reopened days later read "working 3d").
            started: attention == .working ? (run.turnStartedAt ?? run.updatedAt) : run.updatedAt,
            path: run.workingDirectory,
            finishKey: FinishedSessions.key(run: run),
            unseen: attention == .ready,
            unseenSince: attention == .ready ? run.updatedAt : nil,
            snoozedUntil: run.snoozedUntil,
            snoozedAt: run.snoozedAt,
            limitedAt: run.limitedAt,
            limitResetAt: run.limitResetAt,
            limitResumesAt: app.workspace.limitResumeDue(run),
            machine: run.remote?.name ?? MachineName.local,
            machineID: run.remote?.machineID,
            model: run.resolvedModel ?? run.model,
            accountName: accountName(app.profile(for: run)),
            // A session Nook delegated to or forked from another one, or a later model of a comparison.
            parentID: (run.delegation?.parentID ?? run.lineage?.parentID).map { "run:" + $0.uuidString },
            firstPrompt: run.task,
            comparison: comparisons[run.id] ?? 0,
            forked: run.lineage?.kind == .fork,
            launchedBy: app.launcher(of: run),
            worktree: run.isolation == .worktree || run.worktreePath != nil,
            linesAdded: run.changedLinesAdded ?? 0,
            linesRemoved: run.changedLinesRemoved ?? 0,
            changedFiles: run.changedFiles,
            // Its own turn ended while sub-threads it delegated still work: busy through them.
            subThreadsWorking: run.status == .completed && attention == .working ? app.workspace.workingSubThreads(of: run.id) : 0,
            otherProjects: projectNames(run.allOtherProjects, own: run.projectPath),
            // "Regenerate title" is writing a new one: the row's title shimmers until it is there.
            retitling: app.workspace.regeneratingTitles.contains(run.id)
        )
    }

    private func item(_ session: AgentSession, transcript: PastSession?) -> AgentListItem {
        let status: AgentListItem.Status
        if session.approvalID != nil || session.status == .waiting {
            status = .waiting
        } else {
            switch session.status {
            case .running: status = .working
            case .failed: status = .failed
            // Compacting between turns (your /compact): it works, though no turn runs.
            default: status = session.compactingSince != nil ? .working : .idle
            }
        }
        let conversation = app.conversationID(for: session)
        let known = transcript ?? conversation.flatMap { id in app.history.sessions.first { $0.isConversation(id) } }
        let named = AgentFormat.sessionTitle(session, known: known)
        let title = named.isEmpty ? session.project : named
        let branch = known.flatMap { $0.branch.isEmpty ? nil : $0.branch } ?? GitHead.branch(for: session.cwd)
        return AgentListItem(
            id: session.id,
            folder: session.project,
            title: title,
            branch: branch,
            agent: session.name,
            account: account(app.profile(for: session)),
            status: status,
            // Busy: how long this turn runs, not how long ago the session or its conversation started (a resumed old chat).
            started: status == .idle ? (session.updated ?? session.started ?? known?.started)
                : (session.turnStarted ?? session.compactingSince ?? session.updated ?? session.started),
            path: session.cwd,
            finishKey: FinishedSessions.key(session: session),
            unseen: session.status == .done && mayBeUnseen(session.updated),
            unseenSince: session.status == .done && mayBeUnseen(session.updated) ? session.updated : nil,
            machine: MachineName.local,
            model: known?.model ?? "",
            accountName: accountName(app.profile(for: session)),
            firstPrompt: known?.firstPrompt ?? "",
            spawnedTasks: known?.spawnedTasks ?? [],
            launchedBy: known.flatMap(app.launcher(of:)),
            worktree: GitHead.isWorktree(session.cwd),
            linesAdded: session.linesAdded,
            linesRemoved: session.linesRemoved,
            otherProjects: projectNames(session.otherProjects, own: session.cwd)
        )
    }

    /// A session in Nook on another computer: its row as for one here, with that computer as its machine.
    private func item(_ remote: NookRemoteSession) -> AgentListItem {
        let status: AgentListItem.Status
        switch remote.status {
        case .waiting: status = .waiting
        case .input: status = .input
        case .failed: status = .failed
        case .limited: status = .limited
        case .working: status = .working
        case .idle: status = .idle
        case .finished: status = .finished
        }
        let digest = remote.digest
        return AgentListItem(
            id: remote.id,
            folder: remote.folderName,
            title: remote.title,
            branch: digest.branch,
            agent: digest.agent,
            account: nil,
            status: status,
            started: remote.updated,
            path: digest.path ?? digest.folder,
            finishKey: remote.id,
            machine: remote.machineName,
            model: digest.model ?? ""
        )
    }

    /// The names you gave the other projects a session works in (else their folders'), for "Nook + monorepo".
    private func projectNames(_ projects: [String], own: String) -> [String] {
        guard !projects.isEmpty else { return [] }
        let settings = app.workspace.settings
        // A worktree of another project is named after that project, like its main checkout.
        return SessionProjects.names(projects, own: settings.projectDisplayName(own)) {
            settings.projectDisplayName(SessionProjects.root(of: $0) ?? $0)
        }
    }

    private func item(_ session: PastSession) -> AgentListItem {
        AgentListItem(
            id: "past:" + session.id,
            folder: session.project,
            title: AgentFormat.title(session.title),
            branch: session.branch.isEmpty ? nil : session.branch,
            agent: session.agent.name,
            account: account(app.profile(for: session)),
            status: .finished,
            started: session.ended,
            path: session.cwd,
            finishKey: FinishedSessions.key(agent: session.agent.name, conversation: session.sessionID, fallback: "past:" + session.id),
            machine: MachineName.local,
            model: session.model,
            accountName: accountName(app.profile(for: session)),
            firstPrompt: session.firstPrompt,
            spawnedTasks: session.spawnedTasks,
            launchedBy: app.launcher(of: session),
            // No file is read for the history's many rows: the worktrees agents make sit in a "worktrees" folder.
            worktree: session.cwd.contains("/worktrees/")
        )
    }

    /// Finished after you last looked, and not the session you are looking at now.
    /// Finished, so it reads as unseen unless you looked after (`AgentListEntries.seen` decides, from your visits).
    private func mayBeUnseen(_ finished: Date?) -> Bool {
        !app.demoMode && finished != nil
    }
}

extension InboxRow {
    /// A row of the list as the inbox decisions (`InboxLayout`, `AutoSettlePolicy`) see it.
    @MainActor
    init(_ item: AgentListItem, store: InboxStore, finished: FinishedSessions, workspace: WorkspaceManager) {
        let isPast = item.id.hasPrefix("past:")
        // A busy session settles only when you settled it during this busy spell (a turn that hangs).
        let settledBusy = item.isBusy && finished.isMarkedWhileBusy(item.finishKey)
        // Only you settle a chat (or the auto-settle rules you switched on): one that went quiet stays until you handled it,
        // across a restart of Nook too.
        let settled = isPast || settledBusy || (!item.isBusy && finished.contains(item.finishKey))
        let run = item.id.hasPrefix("run:") ? UUID(uuidString: String(item.id.dropFirst(4))) : nil
        self.init(
            id: item.id, title: item.title, project: InboxProject.key(folder: item.folder, path: item.path),
            attention: Self.attention(item),
            pinned: store.state.pinned.contains(item.id), settled: settled,
            snoozedUntil: item.snoozedUntil, snoozedAt: item.snoozedAt, limitedAt: item.limitedAt,
            lastActivity: item.started ?? .distantPast,
            hasOpenRequest: item.status == .waiting || item.status == .input,
            // Messages waiting for the next turn keep it out of the settled shelf.
            hasQueued: run.map { !(workspace.queued[$0]?.isEmpty ?? true) } ?? false,
            isActive: item.isBusy || item.status == .working,
            unread: item.unseen,
            parentID: item.parentID,
            unsettledAt: finished.kept[item.finishKey],
            settledAt: settled ? finished.settledTime(item.finishKey) : nil,
            machine: item.machineID
        )
    }

    private static func attention(_ item: AgentListItem) -> AgentAttention {
        switch item.status {
        case .waiting: return .approval
        case .input: return .input
        case .failed: return .failed
        case .limited: return .limited
        case .working: return .working
        case .idle: return item.unseen ? .ready : .idle
        case .finished: return .finished
        }
    }
}
