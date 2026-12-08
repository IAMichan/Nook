import SwiftUI
import AppKit

/// Your agents in the notch. On the left every session, from whichever agent, started here or in a terminal; on the
/// right the session you picked, or, after the new-session button, the place to start one. A row shows the folder and
/// how long the session has been going, its name, and its branch with the agent's logo; the badge on the logo says
/// whether it runs under a personal or a work account. Finished sessions wait folded away at the bottom.
/// The list is a side panel like the ones on the right (`SidePanel.swift`): drag its line to resize it, and beside a
/// session put it away with the button at the end of its title row or the left toggle in the session's header.
struct AgentsTab: View {
    @Environment(\.panelSidebar) private var sidebar
    @ObservedObject var viewModel: PanelViewModel
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var finishedMarks = FinishedSessions.shared
    /// The sessions on other computers come and change over their live connection.
    @ObservedObject private var machineLinks = NookMachineLinks.shared
    @ObservedObject private var visits = SessionVisits.shared
    /// The sessions open as tabs in the session's header (`SessionTabStrip`).
    @ObservedObject private var sessionTabs = SessionTabs.shared
    /// The pull requests of the sessions, for the status on their tabs.
    @ObservedObject private var pullRequestSync = PullRequestSync.shared
    @ObservedObject private var pullRequestStatuses = PullRequestStatusStore.shared
    @State private var palette = false
    /// The palette opened by the new-session button, on the projects to start in.
    @State private var paletteOnProjects = false
    /// Clones started from "Add project": once one is done its folder becomes a project and the composer opens on it.
    @State private var pendingClones: Set<UUID> = []
    /// How wide the session list is: drag the line beside it, double-click it to reset. Remembered.
    @AppStorage("nook.agents.listWidth") private var listWidth = PanelLayout.agentsList
    /// The list is put away beside a session, for more room for the conversation. Remembered.
    @AppStorage(AgentsListVisibility.hiddenKey) private var listHidden = false
    @State private var totalWidth: Double = 0
    /// The folder picked for a new session: its terminal, browser and changes open beside the composer.
    @State private var newDirectory = ""
    /// The account the new session will use, for the limits beside it.
    @State private var newProfileID: String?
    /// What was open before the footer's pages (pull requests, Actions); empty picks what waits for you, as on a fresh start.
    @State private var beforeFooterPage = ""

    private enum Selection {
        case live(AgentSession)
        case past(PastSession)
        case run(UUID)
        /// A session in Nook on another computer (`NookRemoteSessionID`).
        case remote(String)
        case pullRequests
        case issues
        case actions
        case terminals
        case browser
        case worktrees
        case simulator
        case new
    }

    var body: some View {
        let _ = RedrawCount.note("AgentsTab")
        // Merging every session list is the costly part: worked out once per redraw (`AppModel.agentListSources`).
        let (live, past, transcripts) = app.agentListSources()
        let selection = resolve(live: live, past: past)
        // The running session that is open: remembered, so it stays open once its agent ends it.
        let openLive = live.first { $0.id == viewModel.selectedAgentID }
        // A session with its side panel open needs room for both: the list gives way first, so a narrow window keeps
        // the conversation and the panel side by side for as long as it can.
        let besideRoom = workbench(selection) && viewModel.sessionTool != .conversation
            ? PanelLayout.minimumPanel + PanelSplit.handle + NookTheme.Spacing.sm + 10 : 0
        // Only a session whose header has the toggle to bring the list back can do without it (`canHideList`). Too
        // narrow for both (split view, a small window): the list or what is open, one at a time over the whole width.
        let stacked = PanelLayout.stacks(totalWidth)
        let listShown = stacked ? !listHidden : !listHidden || !canHideList(selection)
        let entries = listEntries(live: live, past: past, transcripts: transcripts)
        // In the main window the list goes away altogether; `PanelSidebarToggle` brings it back.
        let collapsed = sidebar != nil && !listShown
        HStack(alignment: .top, spacing: 0) {
            if listShown {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
                    // In the main window the list is the sidebar: the tabs and Search on top of it.
                    PanelSidebarTop(history: AnyView(SessionHistoryButtons(
                        current: selectedID(selection),
                        back: { goBack(entries) }, forward: { goForward(entries) })), hasToggle: true)
                    // In the sidebar the search field and these buttons share one row.
                    if sidebar == nil { listHeader(selection) }
                    sessionList(entries, selection: selection)
                    if !app.demoMode {
                        PanelFooter(selected: selectedID(selection), open: { open($0) },
                                    openSettings: { app.openSettings() }, history: app.history,
                                    onBack: { viewModel.selectedAgentID = beforeFooterPage })
                    }
                }
                .panelSidebarColumn()
                .listPanel(stacked: stacked, width: $listWidth, defaultWidth: PanelLayout.agentsList, available: totalWidth,
                           rest: PanelLayout.minimumConversation + PanelSplit.handle + besideRoom)
            }

            if !stacked || !listShown {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    // A session's header has the toggle back to the list; a page without one gets a back button above it.
                    if stacked && !canHideList(selection) {
                        PanelBackButton { listHidden = false }
                    }
                    // The page on its own (`AgentsDetail`), made from plain values: what the list reads (hook events, visits,
                    // finished marks, open tabs, pull request statuses) redraws the list, not the conversation beside it.
                    AgentsDetail(page: detailPage(selection), viewModel: viewModel, workspace: app.workspace,
                                 newDirectory: $newDirectory, newProfileID: $newProfileID)
                        .equatable()
                }
                .environment(\.sessionHeaderInset, collapsed ? PanelSidebarMetrics.collapsedHeaderInset : 0)
                .environment(\.sessionTabs, tabsContext(entries, selection: selection))
                // A page without a session's header starts under the title bar's row, clear of the traffic lights.
                .padding(.top, collapsed && !workbench(selection) ? PanelSidebarMetrics.titleBand - PanelSidebarMetrics.contentTop : 0)
                .padding(.leading, listShown ? 10 : collapsed ? PanelSidebarMetrics.collapsedContentLeading : 0)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .background {
            // The sidebar is away by choice: no rail, and no header with a capsule in its place.
            if collapsed { Color.clear.preference(key: PanelSidebarShown.self, value: true) }
        }
        .overlay(alignment: .topLeading) {
            if sidebar != nil {
                PanelSidebarToggle(open: listShown) {
                    withAnimation(NookTheme.reveal) { listHidden.toggle() }
                }
            }
        }
        // Switching sessions is a hard cut: the next one shows with its panels in place, nothing slides in. Inside the
        // list's own animation, so that one only plays when you put the list away or bring it back.
        .transaction(value: selectedID(selection)) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .animation(NookTheme.reveal, value: listShown)
        // Looking at a session counts as having seen what it finished, also with the list put away.
        // Leaving a session counts too: what finished while you watched it is not "new".
        // The agent works in a chat you had marked as finished: it is not finished after all, unless you marked it
        // during this very busy spell. Also while the list is put away.
        .onChange(of: entries.busyKeys) { _, keys in finishedMarks.reconcile(busy: keys) }
        // A tab goes when its chat is settled, once you are not looking at it.
        .onChange(of: finishedMarks.keys) { _, _ in closeSettledTabs(entries, current: selectedID(selection)) }
        .onAppear {
            finishedMarks.reconcile(busy: entries.busyKeys)
            if let openLive { viewModel.lastOpenLiveSession = openLive }
            if Self.isSession(selectedID(selection)) {
                SessionHistory.shared.opened(selectedID(selection))
                sessionTabs.open(selectedID(selection))
            }
        }
        .onChange(of: openLive) { _, session in
            if let session { viewModel.lastOpenLiveSession = session }
        }
        .onChange(of: selectedID(selection)) { _, new in
            if Self.isSession(new) {
                SessionHistory.shared.opened(new)
                sessionTabs.open(new)
            }
            closeSettledTabs(entries, current: new)
            // The session you left is marked seen by `PanelViewModel.selectedAgentID`. The one you open, and the reads
            // of its neighbours, wait until its first frame is drawn: each visit redraws the whole tab.
            Task { @MainActor in
                await Task.yield()
                visits.visit(new)
                prefetchNeighbours(of: new, in: entries)
                prefetchTabNeighbours(of: new)
            }
        }
        // Exactly the width it is given, however wide a row inside wants to be: measuring a row that runs past the window
        // would hand the panels more room than there is and push everything off both sides.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .onLayoutWidthChange { totalWidth = $0 }
        // Where back on a footer page returns to: what was open before the first of them, so hopping between them keeps it.
        .onChange(of: viewModel.selectedAgentID) { previous, id in
            if AgentsPage.footerPages.contains(id), !AgentsPage.footerPages.contains(previous) { beforeFooterPage = previous }
        }
        .overlay(alignment: .top) {
            if palette {
                AgentCommandPalette(viewModel: viewModel, sessions: entries.running + entries.earlier,
                                    current: currentItem(entries, selection), startsInProjects: paletteOnProjects) {
                    palette = false
                    paletteOnProjects = false
                }
                    .id(paletteOnProjects)
                    .padding(.top, 40)
                    .transition(.opacity)
            }
        }
        // "Add project" from the list: the same kind of palette, on the sources a project comes from.
        .overlay(alignment: .top) {
            if viewModel.addsProject {
                AddProjectPalette(workspace: app.workspace, startsAtClone: viewModel.addsProjectByClone,
                                  added: { path in viewModel.addsProject = false; addProject(path) },
                                  cloning: { id in viewModel.addsProject = false; pendingClones.insert(id) },
                                  close: { viewModel.addsProject = false })
                    .padding(.top, 40)
                    .transition(.opacity)
            }
        }
        // One palette at a time.
        .onChange(of: viewModel.addsProject) { _, adds in if adds { palette = false } }
        .onChange(of: palette) { _, open in if open { viewModel.addsProject = false } }
        // A clone started from "Add project" is done: its folder becomes a project and the composer opens on it.
        .onReceive(CloneCenter.shared.$finished) { finished in
            guard let finished, pendingClones.remove(finished.id) != nil else { return }
            addProject(finished.path)
        }
        // A new session asked for anywhere (⌘N, a button, search) opens on the projects to start in.
        .onChange(of: viewModel.picksProjectForNewSession, initial: true) { _, asked in
            guard asked else { return }
            viewModel.picksProjectForNewSession = false
            viewModel.addsProject = false
            paletteOnProjects = true
            palette = true
        }
        .keyCommands(["commandPalette.toggle": { paletteOnProjects = false; palette.toggle(); return true }],
                     context: ["paletteOpen": palette])
        // ⌘⇧[ and ⌘⇧] go to the session above or below in the list, as they go through chats on Chats.
        .keyCommands(["session.previous": { step(-1, in: entries, current: selectedID(selection)) },
                      "session.next": { step(1, in: entries, current: selectedID(selection)) }],
                     enabled: !entries.running.isEmpty || !entries.earlier.isEmpty)
        // ⌘[ / ⌘] back and forward, ⌘B the list, and what the keys do to the open session (pin, settle, rename…).
        .keyCommands(sessionKeys(entries, selection: selection, stacked: stacked))
        // Keep sessions and usage up to date while the tab remains open. Without the loading state: a refresh in the
        // background that flips it redraws the whole window twice for a list that is already there.
        .task {
            // The first refresh waits until the switch to this tab has settled: what it publishes redraws the whole app,
            // and in the middle of the switch that made it stutter.
            try? await Task.sleep(for: NookTheme.tabSettle)
            guard !Task.isCancelled else { return }
            // Also the visit to the open session: Nook and his ring redraw for it.
            visits.visit(selectedID(selection))
            app.hub.refreshDetected()
            app.adoptAccounts()
            app.history.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                app.adoptAccounts()
                app.history.refresh(showsProgress: false)
            }
        }
    }

    // MARK: List header

    /// "Agents" with the button that starts a new session. The left toggle brings the list back and puts it away:
    /// beside the traffic lights in the main window, in the session's header in the notch.
    private func listHeader(_ selection: Selection) -> some View {
        let isNew: Bool = { if case .new = selection { return true }; return false }()
        return PanelListHeader(tr("tab.agents"), sidebarTitle: tr("sidebar.sessions")) { listActions(selection, isNew: isNew) }
            .padding(.bottom, NookTheme.Spacing.xs)
    }

    /// New session: beside the title in the notch, beside the search in the sidebar.
    @ViewBuilder
    private func listActions(_ selection: Selection, isNew: Bool) -> some View {
        if !app.demoMode {
            // First the project the session starts in, in the palette's list of projects.
            PanelNewButton(label: tr("agents.newSession"), active: isNew) { viewModel.requestNewSession() }
        }
    }

    /// Adds a project ("Add project"): pinned, so it is in the pickers and its folder shows when the list is
    /// grouped, and the new-session composer opens on it.
    private func addProject(_ path: String) {
        withAnimation(NookTheme.reveal) {
            app.workspace.settings.addProject(path)
            InboxStore.shared.collapsedProjects.remove(InboxProject.key(folder: (path as NSString).lastPathComponent, path: path))
        }
        PromptLinkInbox.shared.requestProject(path)
        open("new")
    }

    // MARK: Selection

    /// Opens a session or a page; while the tab shows one column at a time, that takes the list's place.
    private func open(_ id: String) {
        viewModel.selectedAgentID = id
        if PanelLayout.stacks(totalWidth) { withAnimation(NookTheme.reveal) { listHidden = true } }
    }

    /// Opens the session `offset` rows from the open one in the list (the first or last one when none of them is open).
    /// False at either end, so the key goes on.
    private func step(_ offset: Int, in entries: AgentListEntries, current: String) -> Bool {
        let ids = (entries.running + entries.earlier).map(\.id)
        guard !ids.isEmpty else { return false }
        let next = ids.firstIndex(of: entries.rowID(current)).map { $0 + offset } ?? (offset > 0 ? 0 : ids.count - 1)
        guard ids.indices.contains(next) else { return false }
        open(ids[next])
        return true
    }

    // MARK: Session tabs

    /// Reads the sessions of the tabs beside the one that opened, as the list does for its rows, so the next tab
    /// you click is ready.
    private func prefetchTabNeighbours(of id: String) {
        let ids = sessionTabs.list.ids
        guard let index = ids.firstIndex(of: id) else { return }
        for neighbour in [index - 1, index + 1] where ids.indices.contains(neighbour) { prefetch(ids[neighbour]) }
    }

    /// The tabs for the open session's header, and for the new-session composer's (there none of them is open, so the
    /// sessions you have open stay a click away while you start another); not on a footer page. A tab whose session
    /// is gone from the list is left out, except the open one, which the header names itself.
    private func tabsContext(_ entries: AgentListEntries, selection: Selection) -> SessionTabsContext? {
        let current = selectedID(selection)
        let composing = current == "new"
        guard !app.demoMode, Self.isSession(current) || composing else { return nil }
        var rows: [String: AgentListItem] = [:]
        for item in entries.running + entries.earlier { rows[item.id] = item }
        var ids = sessionTabs.list.ids
        if !composing, !ids.contains(current) { ids.append(current) }
        let tabs = ids.compactMap { id -> SessionTabsContext.Tab? in
            // A sub-thread has no row of its own: its tab looks like the row that stands in for it.
            let item = rows[id] ?? rows[entries.rowID(id)]
            guard item != nil || id == current else { return nil }
            return SessionTabsContext.Tab(id: id, item: item, pullRequest: item.flatMap(tabPullRequest))
        }
        return SessionTabsContext(
            tabs: tabs, current: current,
            select: { id in
                // A click faster than the hover's rest: the read starts now, before the session's first frame asks for it.
                if id != current { prefetch(id) }
                open(id)
            },
            prefetch: { prefetch($0) },
            close: { id in
                if let next = sessionTabs.close(id, active: current) {
                    open(next)
                } else if id == current {
                    // The last tab: the place to start a new session, as when nothing is open.
                    open("new")
                }
            },
            closeOthers: { id in
                sessionTabs.closeOthers(than: id)
                if id != current { open(id) }
            },
            closeRight: { id in
                let ids = tabs.map(\.id)
                let index = ids.firstIndex(of: id) ?? 0
                sessionTabs.closeRight(of: id)
                if let open = ids.firstIndex(of: current), open > index { self.open(id) }
            },
            closeAll: {
                sessionTabs.closeAll()
                open("new")
            },
            move: { sessionTabs.move($0, onto: $1) },
            newSession: { viewModel.requestNewSession() })
    }

    /// The pull request status for a session's tab: the badge of the requests the branch sync found for it.
    private func tabPullRequest(_ item: AgentListItem) -> PullRequestBadge? {
        var links: [PullRequestLink] = []
        if item.id.hasPrefix("run:"), let id = UUID(uuidString: String(item.id.dropFirst(4))) {
            links = pullRequestSync.links[id] ?? []
        } else if let branch = item.branch {
            links = pullRequestSync.folderLinks[PullRequestSync.folderKey(path: item.path, branch: branch)] ?? []
        }
        return PullRequestBadge.text(links: pullRequestStatuses.current(links))
    }

    /// Closes the tabs of chats you settled (not the open one, and not earlier sessions, which are settled by nature).
    private func closeSettledTabs(_ entries: AgentListEntries, current: String) {
        for id in sessionTabs.list.ids where id != current && !id.hasPrefix("past:") {
            guard let item = (entries.running + entries.earlier).first(where: { $0.id == id }),
                  !item.isBusy, finishedMarks.contains(item.finishKey) else { continue }
            _ = sessionTabs.close(id, active: current)
        }
    }

    // MARK: Keys for the open session

    /// A session of the list, not a page of the footer or the new-session composer: what back and forward step through.
    static func isSession(_ id: String) -> Bool {
        !id.isEmpty && id != "new" && !AgentsPage.footerPages.contains(id) && !AgentsPage.tools.contains(id)
    }

    /// The row of the session that is open, if it is in the list.
    private func currentItem(_ entries: AgentListEntries, _ selection: Selection) -> AgentListItem? {
        let id = selectedID(selection)
        return entries.running.first { $0.id == id } ?? entries.earlier.first { $0.id == id }
    }

    /// The keys that act on the list and the open session. Each lets the key go (false) when it has nothing to act on.
    /// Whether a session on the back and forward trail is still in the list.
    private func exists(_ id: String, in entries: AgentListEntries) -> Bool {
        entries.standIn[id] != nil || entries.running.contains { $0.id == id } || entries.earlier.contains { $0.id == id }
    }

    @discardableResult
    private func goBack(_ entries: AgentListEntries) -> Bool {
        guard let id = SessionHistory.shared.back(exists: { exists($0, in: entries) }) else { return false }
        open(id)
        return true
    }

    @discardableResult
    private func goForward(_ entries: AgentListEntries) -> Bool {
        guard let id = SessionHistory.shared.forward(exists: { exists($0, in: entries) }) else { return false }
        open(id)
        return true
    }

    private func sessionKeys(_ entries: AgentListEntries, selection: Selection, stacked: Bool) -> [String: () -> Bool] {
        let item = currentItem(entries, selection)
        let actions = item.map { OpenSessionActions(item: $0, app: app) }
        return [
            "sidebar.toggle": {
                guard stacked || canHideList(selection) else { return false }
                withAnimation(NookTheme.reveal) { listHidden.toggle() }
                return true
            },
            "session.back": { goBack(entries) },
            "session.forward": { goForward(entries) },
            "session.pin": { actions?.togglePin() ?? false },
            "session.settle": { actions?.toggleSettled() ?? false },
            "session.interrupt": { actions?.interrupt() ?? false },
            "session.openInEditor": { actions?.openInEditor() ?? false },
            "session.copyReference": { actions?.copyReference() ?? false },
            "session.rename": { actions?.rename() ?? false },
        ]
    }

    /// What is shown on the right. Without a choice (or when it is gone): whatever waits for you or works, otherwise the
    /// place to start a new session.
    /// The selections that open in a `SessionWorkbench`, with a side panel beside the conversation.
    private func workbench(_ selection: Selection) -> Bool {
        switch selection {
        case .live, .past, .run, .new: return true
        default: return false
        }
    }

    /// The list can be put away where something brings it back: anywhere in the main window (`PanelSidebarToggle`). In
    /// the notch only where the session's header shows the toggle: a session in a workbench on this Mac, not one on
    /// another machine (its header has no panel toggles) and not the sample data.
    private func canHideList(_ selection: Selection) -> Bool {
        guard !app.demoMode else { return false }
        if sidebar != nil { return true }
        guard workbench(selection) else { return false }
        if case .run(let id) = selection, app.workspace.run(id)?.remote != nil { return false }
        return true
    }

    private func resolve(live: [AgentSession], past: [PastSession]) -> Selection {
        let id = viewModel.selectedAgentID
        if id == "new" { return .new }
        if id == AgentsPage.pullRequests && !app.demoMode { return .pullRequests }
        if id == AgentsPage.issues && !app.demoMode { return .issues }
        if id == AgentsPage.actions && !app.demoMode { return .actions }
        if id == AgentsPage.terminals && !app.demoMode { return .terminals }
        if id == AgentsPage.browser && !app.demoMode { return .browser }
        if id == AgentsPage.worktrees && !app.demoMode { return .worktrees }
        if id == AgentsPage.simulator && !app.demoMode { return .simulator }
        if id.hasPrefix("past:") {
            let key = String(id.dropFirst(5))
            if let session = app.history.sessions.first(where: { $0.id == key }) {
                // Nook already took this conversation over: its session opens in this very frame, with no takeover
                // (spinner, transcript read, second rebuild) in between. The key follows after this redraw, never inside
                // it; its own panels come back, as they do for any session you return to.
                if let taken = app.adoptedRun(for: session) {
                    let target = "run:" + taken.uuidString
                    DispatchQueue.main.async { [viewModel, app] in
                        guard viewModel.selectedAgentID == id else { return }
                        SessionTabs.shared.replace(id, with: target)
                        if app.workspace.run(taken)?.archived == true { app.workspace.setArchived(taken, false) }
                        app.workspace.selectedRunID = taken
                        viewModel.selectedAgentID = target
                    }
                    return .run(taken)
                }
                return .past(session)
            }
        }
        if id.hasPrefix("run:"), let uuid = UUID(uuidString: String(id.dropFirst(4))), app.workspace.run(uuid) != nil {
            return .run(uuid)
        }
        if !app.demoMode, NookRemoteSessionID.parse(id) != nil { return .remote(id) }
        if let session = live.first(where: { $0.id == id }) { return .live(session) }
        // The session you have open ended (its agent closed it, its process quit): it stays open, as its transcript once that
        // is read, otherwise as it last read. Only a session you did not have open gives way to what waits or works.
        if let ended = viewModel.lastOpenLiveSession, ended.id == id {
            return transcript(of: ended).map { .past($0) } ?? .live(ended)
        }
        // A session that waits for you comes before a run that is only busy.
        if let first = live.first(where: { $0.status == .waiting || $0.approvalID != nil }) { return .live(first) }
        if !app.demoMode, let run = app.workspace.activeRuns.first(where: { !$0.archived }) { return .run(run.id) }
        if let first = live.first(where: { $0.status == .running }) { return .live(first) }
        if app.demoMode, let first = live.first { return .live(first) }
        return .new
    }

    /// The earlier session that holds this running session's conversation, once the history has read it.
    private func transcript(of session: AgentSession) -> PastSession? {
        guard let kind = AgentKind(agentName: session.name), let conversation = app.conversationID(for: session) else { return nil }
        return app.history.sessions.first { $0.agent == kind && ($0.sessionID == conversation || $0.earlierIDs.contains(conversation)) }
    }

    private func selectedID(_ selection: Selection) -> String {
        switch selection {
        case .live(let session): return session.id
        case .past(let session): return "past:" + session.id
        case .run(let id): return "run:" + id.uuidString
        case .remote(let id): return id
        case .pullRequests: return AgentsPage.pullRequests
        case .issues: return AgentsPage.issues
        case .actions: return AgentsPage.actions
        case .terminals: return AgentsPage.terminals
        case .browser: return AgentsPage.browser
        case .worktrees: return AgentsPage.worktrees
        case .simulator: return AgentsPage.simulator
        case .new: return "new"
        }
    }

    /// Reads the timelines of the sessions above and below the one that opened, off the main thread, so stepping
    /// through the list with the keyboard opens each without a hitch (the pointer resting on a row does the same).
    private func prefetchNeighbours(of id: String, in entries: AgentListEntries) {
        let ids = (entries.running + entries.earlier).map(\.id)
        guard !app.demoMode, let index = ids.firstIndex(of: id) else { return }
        for neighbour in [index - 1, index + 1] where ids.indices.contains(neighbour) {
            prefetch(ids[neighbour])
        }
    }

    /// Reads what opening `id` shows, off the main thread: a session Nook runs its timeline, an earlier session the
    /// session that took it over (else its transcript), a running session its transcript.
    private func prefetch(_ id: String) {
        guard !app.demoMode else { return }
        if id.hasPrefix("run:"), let run = UUID(uuidString: String(id.dropFirst(4))) {
            app.workspace.prefetchTimeline(run)
        } else if id.hasPrefix("past:") {
            let key = String(id.dropFirst(5))
            guard let session = app.history.sessions.first(where: { $0.id == key }) else { return }
            // One Nook took over opens as its session (see `resolve`): that timeline is what it shows.
            if let taken = app.adoptedRun(for: session) {
                app.workspace.prefetchTimeline(taken)
            } else {
                TranscriptPrefetch.warm(path: session.path)
            }
        } else if let session = app.agentSessions.first(where: { $0.id == id }) {
            TranscriptPrefetch.warm(path: session.transcriptPath.isEmpty ? (transcript(of: session)?.path ?? "") : session.transcriptPath)
        }
    }

    // MARK: List

    private func listEntries(live: [AgentSession], past: [PastSession], transcripts: [String: PastSession]) -> AgentListEntries {
        app.agentListEntries(live: live, past: past, transcripts: transcripts, selected: viewModel.selectedAgentID)
    }

    private func sessionList(_ entries: AgentListEntries, selection: Selection) -> some View {
        // An open sub-thread has no row: its parent's row is the one that shows as open.
        let current = entries.rowID(selectedID(selection))
        return VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            // Workflows that run or ended today, with their steps and questions.
            AgentWorkflowRunsStrip { open($0) }
            TimelineView(.nookTicks(every: 30)) { context in
                AgentInboxList(items: entries.running, past: entries.earlier, current: current, now: context.date,
                               headerActions: sidebar == nil ? nil : AnyView(listActions(selection, isNew: current == "new"))) { open($0) }
            }
        }
    }


    /// What the page beside the list shows, as plain values (`AgentsDetail`).
    private func detailPage(_ selection: Selection) -> AgentsDetail.Page {
        switch selection {
        case .live(let session): return .live(session, profileID: app.profile(for: session)?.id)
        case .past(let session): return .past(session, profileID: app.profile(for: session)?.id)
        case .run(let id):
            let run = app.workspace.run(id)
            return .run(id, directory: run?.workingDirectory ?? "", docked: run?.remote == nil,
                        working: run?.status.isActive ?? false)
        case .remote(let id): return .remote(id)
        case .pullRequests: return .pullRequests
        case .issues: return .issues
        case .actions: return .actions
        case .terminals: return .terminals
        case .browser: return .browser
        case .worktrees: return .worktrees
        case .simulator: return .simulator
        case .new: return .new(demo: app.demoMode, directory: newDirectory, profileID: newProfileID)
        }
    }
}

/// The page beside the Agents list: the open session (its workbench and conversation), a footer page or the new
/// session's composer. Made only from plain values and compared by them (`Equatable`): the list redraws for every hook
/// event, visit, finished mark, open tab and pull request status, and making the workbench and its conversation again
/// each time (its closures always count as changed) was most of what those redraws cost while you read a session.
private struct AgentsDetail: View, Equatable {
    enum Page: Equatable {
        case live(AgentSession, profileID: String?)
        case past(PastSession, profileID: String?)
        case run(UUID, directory: String, docked: Bool, working: Bool)
        case remote(String)
        case pullRequests, issues, actions, terminals, browser, worktrees, simulator
        case new(demo: Bool, directory: String, profileID: String?)
    }

    let page: Page
    let viewModel: PanelViewModel
    let workspace: WorkspaceManager
    /// Where the composer writes the folder and account picked for a new session: the tab keeps them for the panels
    /// beside the composer, and passes them back in `Page.new`.
    let newDirectory: Binding<String>
    let newProfileID: Binding<String?>

    /// The bindings always write the same state of the tab, so they do not count.
    static func == (lhs: AgentsDetail, rhs: AgentsDetail) -> Bool {
        lhs.page == rhs.page && lhs.viewModel === rhs.viewModel && lhs.workspace === rhs.workspace
    }

    var body: some View {
        let _ = RedrawCount.note("AgentsDetail")
        switch page {
        case .live(let session, let profileID):
            SessionWorkbench(viewModel: viewModel, directory: session.cwd, dockSessionPanel: true,
                             agentWorking: session.status == .running || session.status == .waiting,
                             usageProfileID: profileID) { tools in
                AgentSessionDetail(selection: .live(session), headerAccessory: tools)
            }
            .environment(\.sessionOtherProjects, session.otherProjects)
            .id(session.id)
        case .past(let session, let profileID):
            SessionWorkbench(viewModel: viewModel, directory: session.cwd, dockSessionPanel: true,
                             usageProfileID: profileID) { tools in
                // An earlier conversation Nook can run opens as a Nook session: the same panel, composer and pull
                // request status as one started here. The read-only view is for the rest.
                ImportedSession(session: session) {
                    AgentSessionDetail(selection: .past(session), headerAccessory: tools)
                }
            }
            .id("past:" + session.id)
        case .run(let id, let directory, let docked, let working):
            SessionWorkbench(viewModel: viewModel, directory: directory, runID: id, dockSessionPanel: docked,
                             agentWorking: working) { tools in
                AgentRunPanel(workspace: workspace, timelines: workspace.timelineChanges(for: id), runID: id, headerAccessory: tools)
            }
            // Each session gets its own panel state: nothing (a pending "restore files" above all) carries over.
            .id("run:" + id.uuidString)
        case .remote(let id):
            NookRemoteSessionPanel(id: id)
                .id(id)
        case .pullRequests: PullRequestsPanel()
        case .issues: IssuesPanel()
        case .actions: ActionsPanel()
        case .terminals: AgentsToolPage(title: tr("agents.footer.terminals")) { TerminalsView() }
        case .browser: AgentsToolPage(title: tr("agents.footer.browser")) { BrowserView(store: .shared) }
        case .worktrees: AgentsToolPage(title: tr("agents.footer.worktrees")) { WorktreesView() }
        case .simulator: AgentsToolPage(title: tr("agents.footer.simulator")) { SimulatorView() }
        case .new(let demo, let directory, let profileID):
            if demo {
                nothingRunning
            } else {
                SessionWorkbench(viewModel: viewModel, directory: directory, dockSessionPanel: true,
                                 usageProfileID: profileID, usageOnlyPanel: true) { tools in
                    NewSessionComposer(headerAccessory: tools, onDirectory: { newDirectory.wrappedValue = $0 },
                                       onProfile: { newProfileID.wrappedValue = $0 }) { id in
                        // A browser or terminal opened beside the new session stays open.
                        viewModel.continueSession(as: "run:" + id.uuidString, from: "new")
                    }
                }
            }
        }
    }

    /// Sample data only: nothing to start.
    private var nothingRunning: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            Text(tr("agents.noneWorkingNow"))
                .font(NookTheme.TextStyle.title)
                .foregroundStyle(NookTheme.paper)
            Text(tr("agents.nothingRunningDetail"))
                .font(NookTheme.TextStyle.body)
                .foregroundStyle(NookTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Whether the session list on the left of the Agents tab is put away; shared by the tab and the toggle in a
/// session's header (`SessionToolSwitch`).
enum AgentsListVisibility {
    static let hiddenKey = "nook.agents.listHidden"
}

// MARK: Session row

/// One session in the list, the same for every kind of session.
struct AgentListItem: Identifiable, Equatable {
    enum Status { case working, waiting, input, failed, limited, idle, finished }

    /// The selection id: a hub session id, "run:<uuid>" or "past:<id>".
    let id: String
    let folder: String
    let title: String
    let branch: String?
    /// The agent's display name, for its logo.
    let agent: String
    let account: AccountTag?
    var status: Status
    /// Working or waiting: when it started. Otherwise: when it was last active.
    let started: Date?
    let path: String
    /// Identifies the conversation for "mark as finished", the same for a running and an earlier session of it.
    let finishKey: String
    /// Finished after you last looked at it: "done" in green until you open it.
    var unseen = false
    /// When it finished, for a row that may read as unseen; whether it does follows your visits (`AgentListEntries.seen`).
    var unseenSince: Date? = nil
    /// Snoozed by you: out of the way until the snooze ends or the session needs you.
    var snoozedUntil: Date? = nil
    var snoozedAt: Date? = nil
    /// Stopped by a usage limit since then, and when that limit resets (a session Nook runs).
    var limitedAt: Date? = nil
    var limitResetAt: Date? = nil
    /// When a session a usage limit stopped goes on by itself ("Resume at reset"); nil when it waits for you.
    var limitResumesAt: Date? = nil
    /// For the hover card: the machine it runs on, the model, and the account's name.
    var machine = ""
    /// The SSH machine it runs on (`RemoteMachine.id`); nil on this Mac. The auto-settle rules can differ per machine.
    var machineID: String? = nil
    var model = ""
    var accountName = ""
    /// The session this one was started from: its list id ("run:<uuid>", a hub session id or "past:<id>").
    var parentID: String? = nil
    /// The first prompt and the tasks the session started for others, to find a spawned session's parent
    /// (`SpawnedSessions`).
    var firstPrompt = ""
    var spawnedTasks: [String] = []
    /// The first session of a model comparison: how many other models got the same prompt (they sit under it).
    var comparison = 0
    /// Forked from another session (/fork): a branch mark before its name.
    var forked = false
    /// Launched by another session from its shell (`LaunchedSessions`): a mark before its name that says which one.
    var launchedBy: SessionLauncher? = nil
    /// Works in a linked git worktree rather than the repository's own folder: its branch shows a worktree mark.
    var worktree = false
    /// The lines it added and removed (counted by the hooks, or read from git for sessions Nook runs), and for sessions
    /// Nook runs the files it changed: the row shows the lines, the file count only when git counted no lines (binary).
    var linesAdded = 0
    var linesRemoved = 0
    var changedFiles: Int? = nil
    /// Its own turn ended, but this many sub-threads it delegated still work (`DelegatedTask.workingSubThreads`).
    var subThreadsWorking = 0
    /// The names of the other projects it changed files in (`SessionProjects`): the row says "Nook + monorepo".
    var otherProjects: [String] = []
    /// "Regenerate title" is writing a new title for it (a session Nook runs): its title shimmers meanwhile.
    var retitling = false

    /// Busy or waiting for you: it cannot be marked as finished yet.
    var isBusy: Bool { status == .working || status == .waiting || status == .input }

    func markedFinished() -> AgentListItem {
        var finished = self
        finished.status = .finished
        finished.unseen = false
        finished.snoozedUntil = nil
        finished.snoozedAt = nil
        return finished
    }
}

/// The project a session row names: the name you gave it (else its folder's) and its badge (your icon, else its initials
/// on a tint picked from the name, `ProjectIcon.defaultIcon`).
struct RowProject: Equatable {
    var name: String
    var icon: ProjectIcon
    /// The project's folder on this Mac, for the row's Project menu and its own icon; nil for a project elsewhere.
    var path: String?
    /// You set the icon yourself (Settings › Projects, or a color from the row's menu): it wins over the project's favicon.
    var custom = false
}

extension RowProject {
    /// The project folders on this Mac by the name their sessions are listed under (`InboxProject.key`): the projects you
    /// set something for, your favorites, the recent ones and the last one. Made from settings only; a row never touches
    /// the disk to find its project.
    @MainActor
    static func folders(_ settings: WorkspaceSettings) -> [String: String] {
        var folders: [String: String] = [:]
        let known = settings.projectOverrides.projects + settings.favoriteProjects + settings.recentProjects + [settings.lastProject]
        for path in known where !path.isEmpty {
            let key = InboxProject.key(folder: (path as NSString).lastPathComponent, path: path)
            if key != InboxProject.none, folders[key] == nil { folders[key] = path }
        }
        return folders
    }

    /// The project a session names: the name you gave it and its badge, for every session with a project. A session in a
    /// folder not known yet goes by its folder's name; one without a project gets none.
    @MainActor
    static func of(_ item: AgentListItem, settings: WorkspaceSettings, projects: [String: String]) -> RowProject? {
        of(folder: item.folder, path: item.path, local: item.machine == MachineName.local, settings: settings, projects: projects)
    }

    /// The same for a session known by its folder and path only (a search result).
    @MainActor
    static func of(folder: String, path itemPath: String, local: Bool, settings: WorkspaceSettings,
                   projects: [String: String]) -> RowProject? {
        let key = InboxProject.key(folder: folder, path: itemPath)
        guard key != InboxProject.none else { return nil }
        let path = projects[key] ?? (local && (itemPath as NSString).lastPathComponent == key ? itemPath : nil)
        let name = path.map(settings.projectDisplayName) ?? key
        let own = path.flatMap(settings.projectIcon)
        let icon = own ?? .monogram(ProjectIcon.initials(name), ProjectIcon.defaultTint(key))
        return RowProject(name: name, icon: icon, path: path, custom: own != nil)
    }
}

/// A project's badge in a session row (the row names the project beside it): the icon you set, else the
/// project's own favicon or app icon (`ProjectFavicons`), else its initials on its tint.
struct ProjectBadge: View {
    let project: RowProject
    var size: CGFloat = 18

    var body: some View {
        ProjectIconView(icon: project.custom ? project.icon : nil, size: size, folder: project.path, fallback: project.icon)
            .foregroundStyle(NookTheme.textSecondary)
    }
}

/// What a row can do on hover: the right slot swaps, without shifting the layout, between the
/// status and these buttons.
struct AgentRowActions {
    var pinned: Bool
    var onPin: () -> Void
    var settled: Bool
    var onSettle: () -> Void
    var onWake: (() -> Void)? = nil
    /// While a usage limit holds the session: when it resets, for "until the limit resets".
    var limitResetsAt: Date? = nil
    /// Snoozes until a moment (a snooze option's end, the limit's reset); snoozing and waking are for sessions Nook runs.
    var onSnoozeUntil: ((Date) -> Void)? = nil
    var onSnoozeCustom: (() -> Void)? = nil
    /// Snoozes until the session needs you again (`SnoozePolicy.untilNeeded`).
    var onSnoozeUntilNeeded: (() -> Void)? = nil
    /// Settle (or Un-settle) and Wake pressed and dragged up or down: the same for every row swept (`SessionSweep`).
    var onSettleSweep: (([String]) -> Void)? = nil
    var onWakeSweep: (([String]) -> Void)? = nil
}

/// The sweep of the Agents list (`RowSweep`): Settle, Un-settle or Wake on one row, dragged over the rows of its section.
@MainActor
enum SessionSweep {
    static let rows = RowSweep<String>()
}

/// A session row: its folder with the status or how long ago, its name, and a line of what it did
/// (branch, changes, pull request) with the agent's logo. A row that asks nothing of you recedes (lighter text, normal
/// weight, working rows dimmed) so what needs you is the only loud thing.
struct AgentListRow: View, Equatable {
    let item: AgentListItem
    let now: Date
    let selected: Bool
    var receded = false
    var pinned = false
    var woke = false
    /// One line, for the snoozed and settled shelves.
    var slim = false
    /// Under its project's header, which already names the folder: the agent's logo, the name and the status, and under
    /// it the branch, changes and pull request when there are any.
    var grouped = false
    /// When a snoozed row wakes, as text ("tot 9:00").
    var wakeLabel: String? = nil
    /// The project it belongs to, by the name and badge you gave it: on the first line in place of the folder, and before
    /// the name on a shelf row. Nil for a session without a project.
    var project: RowProject? = nil
    var actions: AgentRowActions? = nil
    /// The session's pull requests, of its branch now and of the ones it worked on before: "#12" (or "#12 +1") on the row,
    /// and each of them in the card it shows on hover.
    var pullRequests = SessionPullRequests(current: [])
    /// While ⌘ is held: the number that opens this row (⌘1–⌘9), shown in the right slot.
    var jumpHint: Int? = nil
    /// The keyboard is on this row in the list (↑/↓ after F6): lit as under the pointer.
    var keyFocused = false
    /// A sweep started on this row's button: its buttons stay while the pointer is elsewhere.
    var sweepOrigin = false
    /// Opens the session with a pull request beside it, from the card of the row's badge.
    var openPullRequest: (URL) -> Void = { _ in }
    /// Opens the session on a file's change (its path relative to the session's folder), from the card of the row's changes.
    var openChange: (String) -> Void = { _ in }
    let action: () -> Void

    /// What the row draws, so `.equatable()` skips redrawing a row whose inputs did not change. The closures are left
    /// out: they act on the same state whichever copy of them the row holds.
    static func == (lhs: AgentListRow, rhs: AgentListRow) -> Bool {
        lhs.item == rhs.item && lhs.now == rhs.now && lhs.selected == rhs.selected && lhs.receded == rhs.receded
            && lhs.jumpHint == rhs.jumpHint && lhs.keyFocused == rhs.keyFocused && lhs.sweepOrigin == rhs.sweepOrigin
            && lhs.pinned == rhs.pinned && lhs.woke == rhs.woke && lhs.slim == rhs.slim && lhs.grouped == rhs.grouped
            && lhs.wakeLabel == rhs.wakeLabel && lhs.pullRequests == rhs.pullRequests && lhs.project == rhs.project
            && lhs.actions?.pinned == rhs.actions?.pinned && lhs.actions?.settled == rhs.actions?.settled
            && (lhs.actions?.onSnoozeUntil != nil) == (rhs.actions?.onSnoozeUntil != nil)
            && (lhs.actions?.onWake != nil) == (rhs.actions?.onWake != nil)
            && (lhs.actions != nil) == (rhs.actions != nil)
    }

    @State private var hovering = false
    /// The hover buttons are built: from the row's first hover until a while after the pointer left it (see `body`).
    @State private var actionsBuilt = false
    /// How long a row keeps its hover buttons after the pointer left it: long enough that going back to it, or over the
    /// list again, does not build them anew on every hover, short enough that a list you moved over does not keep them all.
    static let actionsKept: TimeInterval = 4
    /// The pending let-go of the hover buttons; not state any view draws from.
    @State private var release = Unobserved<Timer?>(nil)
    /// The pointer is on the hover buttons.
    @State private var onActions = false
    /// The pointer is on the changes or the pull request, which show their own card instead of the row's.
    @State private var onDetail = false
    /// Too narrow for the status's word beside the name (a narrow sidebar): the status is only its mark.
    @State private var narrow = false
    /// Below this width a one-line row keeps the name readable by showing the status as its mark only.
    static let narrowWidth: CGFloat = 200
    /// A row of one line, and the first line of a row under its project's header.
    static let lineHeight: CGFloat = 36
    /// Where the name starts under a project's header: past the folder's mark, so it lines up with the project's name.
    static let groupedIndent: CGFloat = 36

    /// No fill at rest: the rows read as one list, and only the one under the pointer or the selected one lifts.
    private var background: Color { NookTheme.rowFill(selected: selected, hovering: hovering || keyFocused, rest: .clear) }
    /// A tighter row: a shelf row, or a row under its project's header.
    private var compact: Bool { slim || grouped }
    private var dimmed: Bool { item.status == .finished || slim }
    private var restOpacity: Double { receded && item.status == .working && !hovering && !selected ? 0.7 : 1 }
    /// The hover buttons show: under the pointer, or while a sweep that started on this row runs.
    private var actionsShown: Bool { hovering || sweepOrigin }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: action) { content }
                .buttonStyle(.nookPlain)
            // Built on the row's first hover, then kept for a while and only faded: a menu and two or three buttons in every
            // row of a long list were AppKit views, hover regions and accessibility nodes for buttons nobody saw, so a row
            // nobody points at has none; building them again on every hover cost each hover a frame. Kept for good, a
            // sidebar you had moved over held them in every row: about half of each row's responders, which SwiftUI walks
            // on every change of focus (with a long session open, an eighth of the window's responders).
            if let actions, actionsBuilt || sweepOrigin {
                hoverActions(actions)
                    // Only the buttons themselves hold the card back: with the backdrop's fade and the padding counted, a
                    // one-line row in a narrow list was "on the buttons" nearly everywhere and never showed its card.
                    .onHover { onActions = $0 }
                    .rowActionsBackdrop(background)
                    // Level with the first line, where the status they replace sits.
                    .padding(.top, compact ? (Self.lineHeight - 22) / 2 : NookTheme.Spacing.md)
                    .padding(.trailing, NookTheme.Spacing.md)
                    // Only their fade is animated; the row's fill behind them follows the pointer at once.
                    .animation(NookTheme.hover) { $0.opacity(actionsShown ? 1 : 0) }
                    .allowsHitTesting(actionsShown)
                    .accessibilityHidden(!actionsShown)
            }
        }
        .onHover { inside in
            hovering = inside
            if inside, !actionsBuilt { actionsBuilt = true }
            if inside { cancelRelease() } else { scheduleRelease() }
        }
        // A sweep keeps the buttons of the row it started on; once it ends with the pointer elsewhere they go too.
        .onChange(of: sweepOrigin) { _, now in if !now, !hovering { scheduleRelease() } }
        .onDisappear { cancelRelease() }
        // The buttons go with the pointer, and may not get to say it left them.
        .onChange(of: hovering) { _, now in if !now { onActions = false } }
        // Closed over the buttons, so their first click is not spent closing the card. Warm: moving down the list with a
        // card open opens the next row's at once (`HoverCardWarmth`).
        .hoverCard(suppressed: onActions || onDetail, warm: true) { AgentHoverCard(item: item) }
        .accessibilityElement(children: .combine)
        // The hover buttons are merged away above, so VoiceOver gets them as the row's actions.
        .accessibilityActions {
            if let actions {
                Button(actions.pinned ? tr("inbox.unpin") : tr("inbox.pin"), action: actions.onPin)
                Button(actions.settled ? tr("inbox.reopen") : tr("inbox.settle"), action: actions.onSettle)
                if let onWake = actions.onWake {
                    Button(tr("agents.snooze.cancel"), action: onWake)
                }
                if let onSnooze = actions.onSnoozeUntil {
                    SnoozeMenuItems(now: now, limitResetsAt: actions.limitResetsAt, onUntil: onSnooze,
                                    onCustom: actions.onSnoozeCustom, onUntilNeeded: actions.onSnoozeUntilNeeded)
                }
            }
        }
    }

    private var content: some View {
        Group {
            if slim { slimBody } else if grouped { groupedBody } else { fullBody }
        }
        .padding(.leading, grouped ? Self.groupedIndent : NookTheme.Spacing.md + NookTheme.Spacing.xxs)
        .padding(.trailing, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
        .padding(.vertical, compact ? NookTheme.Spacing.sm : NookTheme.Spacing.md)
        .frame(maxWidth: .infinity, minHeight: compact ? Self.lineHeight : nil, alignment: .leading)
        // The fill is never animated: it lifts in the frame the pointer arrives, as a list should.
        .background {
            NookTheme.shape(NookTheme.Radius.chip).fill(background)
                .transaction { $0.animation = nil }
        }
        // Only whether it is narrow is kept, so resizing the list redraws a row only when that flips.
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.narrowWidth } action: { narrow = $0 }
        .contentShape(Rectangle())
        .animation(NookTheme.hover) { $0.opacity(restOpacity) }
    }

    /// Lets the hover buttons go `actionsKept` after the pointer left, the last time it left: a leave before it is
    /// forgotten. In the default run loop mode only, so not while a menu of the buttons is open (the pointer is on the
    /// menu, not the row), which would lose its buttons under it. A sweep that started here keeps them regardless.
    private func scheduleRelease() {
        cancelRelease()
        let timer = Timer(timeInterval: Self.actionsKept, repeats: false) { _ in
            MainActor.assumeIsolated {
                release.value = nil
                if !hovering, !onActions { actionsBuilt = false }
            }
        }
        release.value = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    private func cancelRelease() {
        release.value?.invalidate()
        release.value = nil
    }

    /// The right slot, faded out under the hover buttons that take its place.
    private var fadingSlot: some View {
        slot.animation(NookTheme.hover) { $0.opacity(hovering && actions != nil ? 0 : 1) }
    }

    /// Three lines: the folder with the status or how long ago on the right; the session's
    /// name; and the branch, its changes, the pull request and the agent's logo. Without any of those the logo moves up
    /// beside the name and the row keeps two lines. The hover card has the rest.
    private var fullBody: some View {
        AgentRowLayout(folder: SessionProjects.label(own: ownProject, others: item.otherProjects),
                       hasMeta: hasMeta) {
            fadingSlot
        } title: {
            marks
            title
        } logo: {
            logo(size: 14)
        } meta: {
            metaLine
        } mark: {
            if let project { return AnyView(ProjectBadge(project: project)) }
            guard withoutProject else { return nil }
            return AnyView(Image(icon: "square.dashed").font(NookTheme.textFont(9.5, .semibold)))
        }
    }

    /// The session's own project, as the first line names it.
    private var ownProject: String { project?.name ?? (withoutProject ? tr("inbox.project.none") : item.folder) }

    /// Under its project's header, which names only its own project: "+ monorepo" on the line under the name.
    @ViewBuilder
    private var otherProjectsMark: some View {
        if grouped, !item.otherProjects.isEmpty {
            HStack(spacing: 3) {
                Image(icon: "folder").font(NookTheme.textFont(9, .semibold))
                Text("+ " + item.otherProjects.joined(separator: " + ")).nookTipWhenCut("+ " + item.otherProjects.joined(separator: " + "))
            }
            .accessibilityLabel(tr("agents.projects.others", item.otherProjects.joined(separator: ", ")))
        }
    }

    /// A session started with "No project" (or in the home folder): its first line says so, as the project folders in
    /// the list do, instead of the name of the scratch folder Nook made for it.
    private var withoutProject: Bool {
        project == nil && InboxProject.key(folder: item.folder, path: item.path) == InboxProject.none
    }

    @ViewBuilder
    private var title: some View {
        if item.retitling {
            // A new title is being written: the old one shimmers until it comes (`ShimmerText`, run by Core Animation).
            ShimmerText(text: item.title)
                .font(receded ? NookTheme.TextStyle.body : NookTheme.TextStyle.strong)
                .lineLimit(1)
                .layoutPriority(1)
                .nookTip(tr("ws.title.regenerating"))
                .accessibilityLabel(tr("ws.title.regenerating.accessibility", item.title))
        } else {
            AgentRowTitle(title: item.title, receded: receded, dimmed: dimmed)
        }
    }

    private func logo(size: CGFloat) -> some View {
        // Grey at rest, its brand color under the pointer or when selected. The 3 pt for the account badge is kept on
        // every row, so logos with and without a badge stand in one column.
        AgentMark(agent: item.agent, account: item.account, size: size, dimmed: dimmed, ring: background,
                  quiet: !hovering && !selected)
            .padding(.trailing, 3)
    }

    private var shownBranch: String? {
        guard let branch = item.branch, !branch.isEmpty, branch != item.folder else { return nil }
        return branch
    }

    private var hasChanges: Bool { item.linesAdded + item.linesRemoved > 0 || (item.changedFiles ?? 0) > 0 }

    /// Anything for the line under the name: a branch, changes, or a pull request.
    private var hasMeta: Bool {
        shownBranch != nil || hasChanges || !pullRequests.isEmpty || (grouped && !item.otherProjects.isEmpty)
            || item.launchedBy != nil
    }

    /// "↳ via Antigravity": another agent started this session, first on the line under its name so a session you never
    /// started yourself reads as such at a glance. The tooltip names the session it came from.
    @ViewBuilder
    private var launcherMark: some View {
        if let launcher = item.launchedBy {
            HStack(spacing: NookTheme.Spacing.xs) {
                Image(icon: SessionLauncher.symbol).font(NookTheme.font(9.5, .semibold))
                if !launcher.agent.isEmpty {
                    Text(tr("launched.via", launcher.agent)).lineLimit(1)
                }
            }
            .foregroundStyle(NookTheme.textSecondary)
            .fixedSize()
            .nookTip(launcher.label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(launcher.label)
        }
    }

    /// "feature/calm-ui  +120 −8  [#12]": the branch, cut in the middle when it is long, then what the session changed
    /// and the pull request last, so its mark keeps one column at the right edge whether or not a row has changes.
    private var metaLine: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            launcherMark
            if let branch = shownBranch {
                AgentRowBranch(branch: branch)
            }
            otherProjectsMark
            Spacer(minLength: 0)
            changes
            pullRequestPill
        }
        .font(NookTheme.TextStyle.detail)
        .foregroundStyle(NookTheme.textTertiary)
    }

    /// The pull request badge; on hover a card with its title, state, branches, size and checks.
    @ViewBuilder
    private var pullRequestPill: some View {
        if let badge = pullRequests.badge {
            PullRequestPill(badge: badge, compact: true, tooltip: false)
                .detailCard(onDetail: $onDetail) { RowPullRequestCard(pullRequests: pullRequests, onOpen: openPullRequest) }
        }
    }

    /// The changes of a session on this Mac open the list of changed files on hover; a remote one has no folder here.
    private var showsChangesCard: Bool { !item.path.isEmpty && item.machine == MachineName.local }

    /// "+120 −8" for every session with changed lines; the number of changed files only when no lines were counted
    /// (binary files only). On hover a card lists the files with their lines.
    private var changes: some View {
        changeCount
            .detailCard(enabled: showsChangesCard, onDetail: $onDetail) {
                RowChangesCard(directory: item.path, countedAdded: item.linesAdded, countedRemoved: item.linesRemoved, onOpen: openChange)
            }
    }

    @ViewBuilder
    private var changeCount: some View {
        if item.linesAdded + item.linesRemoved > 0 {
            HStack(spacing: NookTheme.Spacing.xs) {
                Text("+\(item.linesAdded)").foregroundStyle(dimmed ? NookTheme.textTertiary : NookTheme.diffAdded)
                Text("−\(item.linesRemoved)").foregroundStyle(dimmed ? NookTheme.textTertiary : NookTheme.diffRemoved)
            }
            .font(NookTheme.mono(10.5))
            .fixedSize()
        } else if let files = item.changedFiles, files > 0 {
            HStack(spacing: 3) {
                NookSymbol("doc", size: 10).font(NookTheme.font(9.5, .semibold))
                Text("\(files)").monospacedDigit()
            }
            .fixedSize()
            .accessibilityLabel(tr("agents.git.changes", files))
        }
    }

    /// Under the project's header, lined up with its name: the name with the marks before it and the status or how long
    /// ago on the right; under it the branch, pull request and changes, ending in the agent's logo. Without those the
    /// row is one line and the logo stands beside the status.
    private var groupedBody: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            HStack(spacing: NookTheme.Spacing.sm) {
                marks
                title
                Spacer(minLength: NookTheme.Spacing.xs)
                if !hasMeta { logo(size: 13) }
                fadingSlot
            }
            .frame(minHeight: Self.lineHeight - NookTheme.Spacing.lg)
            if hasMeta {
                HStack(spacing: NookTheme.Spacing.sm) {
                    metaLine
                    logo(size: 13)
                }
                .frame(height: 16)
            }
        }
    }

    /// Pinned, forked, or the first of a model comparison: a quiet mark before the name. Who launched it is on the line
    /// under the name (`launcherMark`).
    @ViewBuilder
    private var marks: some View {
        if pinned {
            Image(icon: "pin.fill").font(NookTheme.font(9)).foregroundStyle(NookTheme.textTertiary)
        }
        if item.forked {
            Image(icon: "arrow.triangle.branch")
                .font(NookTheme.font(10))
                .foregroundStyle(NookTheme.textTertiary)
                .nookTip(tr("lineage.forked"))
                .accessibilityLabel(tr("lineage.forked"))
        }
        if item.comparison > 0 {
            Image(icon: "square.stack.3d.up")
                .font(NookTheme.font(10))
                .foregroundStyle(NookTheme.textTertiary)
                .nookTip(tr("compare.group", item.comparison + 1))
                .accessibilityLabel(tr("compare.group", item.comparison + 1))
        }
    }

    private var slimBody: some View {
        HStack(spacing: NookTheme.Spacing.md) {
            // The project's badge says where it belongs; the agent's logo is in the hover card.
            if let project {
                ProjectBadge(project: project).opacity(0.8)
            } else {
                AgentMark(agent: item.agent, account: item.account, size: 16, dimmed: true, ring: background)
            }
            Text(item.title)
                .font(NookTheme.TextStyle.body)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: NookTheme.Spacing.xs)
            pullRequestPill
            fadingSlot
        }
    }

    /// A one-line row in a narrow list shows its status as a mark only.
    private var compactStatus: Bool { compact && narrow }

    /// The right slot: the wake time of a snoozed row, "Wakker" for one that woke, otherwise the status or how long ago.
    @ViewBuilder
    private var slot: some View {
        if let jumpHint {
            NookKeyHint(text: "⌘\(jumpHint)")
        } else if let wakeLabel {
            AgentStatusBadge(state: .snoozed, detail: wakeLabel, markOnly: compactStatus)
        } else if woke {
            AgentStatusBadge(state: .woke, markOnly: compactStatus)
        } else {
            time
        }
    }

    @ViewBuilder
    private func hoverActions(_ actions: AgentRowActions) -> some View {
        HStack(spacing: NookTheme.Spacing.xxs) {
            // A narrow one-line row keeps one button, so its hover card shows over nearly the whole row: snooze and pin
            // are in its right-click menu.
            if let onSnooze = actions.onSnoozeUntil, !compactStatus {
                Menu {
                    SnoozeMenuItems(now: now, limitResetsAt: actions.limitResetsAt, onUntil: onSnooze,
                                    onCustom: actions.onSnoozeCustom, onUntilNeeded: actions.onSnoozeUntilNeeded)
                } label: {
                    rowIcon("clock", tr("agents.snooze.menu"))
                }
                .composerMenu()
                .accessibilityLabel(tr("agents.snooze.menu"))
            }
            if let onWake = actions.onWake {
                // Dragged up or down, Wake takes the snoozed rows in between along; its one tip says so.
                RowActionButton(symbol: "alarm", label: tr("agents.snooze.cancel"),
                                tip: actions.onWakeSweep != nil ? tr("inbox.sweep.help.wake") : tr("agents.snooze.cancel"),
                                action: onWake)
                    .sweeps(SessionSweep.rows, from: item.id, enabled: actions.onWakeSweep != nil) { actions.onWakeSweep?($0) }
            }
            if !compactStatus {
                let label = actions.pinned ? tr("inbox.unpin") : tr("inbox.pin")
                RowActionButton(symbol: actions.pinned ? "pin.slash" : "pin", label: label, tip: label, action: actions.onPin)
            }
            // Dragged up or down, Settle (or Un-settle) takes the rows of the section in between along; its one tip says so.
            let settleLabel = actions.settled ? tr("inbox.reopen") : tr("inbox.settle")
            RowActionButton(symbol: actions.settled ? "arrow.uturn.backward" : "checkmark", label: settleLabel,
                            tip: actions.onSettleSweep != nil
                                ? tr(actions.settled ? "inbox.sweep.help.unsettle" : "inbox.sweep.help.settle") : settleLabel,
                            action: actions.onSettle)
                .sweeps(SessionSweep.rows, from: item.id, enabled: actions.onSettleSweep != nil) { actions.onSettleSweep?($0) }
        }
    }

    private func rowIcon(_ symbol: String, _ label: String) -> some View {
        Image(icon: symbol)
            .font(NookTheme.font(11, .medium))
            .foregroundStyle(NookTheme.textSecondary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .pointerStyle(.link)
            .accessibilityLabel(label)
    }

    /// A hover button of the row: `ToolbarIconButton`'s look. Only a button that also sweeps has a tip (`nookTip`), which
    /// says so; a tip that would only repeat the label is left out.
    private struct RowActionButton: View {
        let symbol: String
        let label: String
        let tip: String
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Image(icon: symbol)
                    .font(NookTheme.font(11, .medium))
                    .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
                    .frame(width: 22, height: 22)
                    .roundedBackground(hovering ? NookTheme.graphite : Color.clear, radius: NookTheme.Radius.chip)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .onHover { hovering = $0 }
            .pointerStyle(.link)
            .nookTip(tip, enabled: tip != label)
            .accessibilityLabel(label)
        }
    }

    /// The status as a badge ("Bezig 3m", "Goedkeuring", "Klaar"), otherwise how long ago. One source: `AgentStatusStyle`.
    @ViewBuilder
    private var time: some View {
        switch item.status {
        case .working where item.subThreadsWorking > 0:
            // Busy through its sub-threads: how many, instead of how long its own (ended) turn ran.
            let count = item.subThreadsWorking
            AgentStatusBadge(state: .working, detail: count == 1 ? tr("inbox.thread.one") : tr("inbox.thread.many", count),
                             markOnly: compactStatus)
        case .working:
            AgentStatusBadge(state: .working, detail: item.started.map { AgentFormat.short(now.timeIntervalSince($0)) }, markOnly: compactStatus)
        case .waiting:
            AgentStatusBadge(state: .approval, markOnly: compactStatus)
        case .input:
            AgentStatusBadge(state: .input, markOnly: compactStatus)
        case .failed:
            AgentStatusBadge(state: .failed, markOnly: compactStatus)
        case .limited:
            // Going on by itself: when, so a row of sessions that all start again at the reset is no surprise.
            AgentStatusBadge(state: .limited,
                             detail: item.limitResumesAt.map { tr("agents.limit.resumes", AgentFormat.upcoming(max($0, now), now: now)) },
                             markOnly: compactStatus)
        case .idle where item.unseen:
            AgentStatusBadge(state: .ready, markOnly: compactStatus)
        case .idle, .finished:
            if let started = item.started {
                Text(AgentFormat.short(now.timeIntervalSince(started)))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                    .fixedSize()
            }
        }
    }
}

/// What a row shows on hover, as in the Claude app: the session's name, then its project, the machine it runs on, its
/// branch, and the model with the account it runs on. Once it is done, also the git step its branch needs.
struct AgentHoverCard: View {
    let item: AgentListItem

    var body: some View {
        HoverCard(title: item.title) {
            HoverCardRow(symbol: "folder", text: SessionProjects.label(own: item.folder, others: item.otherProjects,
                                                                       shown: item.otherProjects.count),
                         help: item.path.isEmpty ? nil : AgentPathFormat.tilde(item.path))
            if !item.machine.isEmpty {
                HoverCardRow(symbol: "laptopcomputer", text: item.machine)
            }
            HoverCardRow(symbol: "arrow.triangle.branch", text: item.branch ?? tr("agents.noBranch"))
            HStack(spacing: NookTheme.Spacing.md) {
                AgentMark(agent: item.agent, account: item.account, size: 14, ring: DropdownStyle.panel)
                    .frame(width: 16)
                Text(modelLine)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(NookTheme.TextStyle.body)
            .foregroundStyle(NookTheme.textTertiary)
            if !item.firstPrompt.isEmpty && item.firstPrompt != item.title {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(tr("agents.card.task"))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                    Text(item.firstPrompt)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textSecondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Done: the git step its branch needs, right here, as in the session panel's commit row.
            if !item.isBusy, !item.path.isEmpty {
                HoverCardGitAction(runID: runID, directory: item.path)
            }
        }
    }

    /// The session Nook runs behind a "run:<uuid>" row; nil for one it only sees.
    private var runID: UUID? {
        item.id.hasPrefix("run:") ? UUID(uuidString: String(item.id.dropFirst(4))) : nil
    }

    /// "Claude Sonnet 5.5 · Personal"; the agent's name when the model is not known.
    private var modelLine: String {
        let model = AgentFormat.model(item.model)
        let first = model.isEmpty ? item.agent : model
        return item.accountName.isEmpty ? first : "\(first) · \(item.accountName)"
    }
}

/// The conversation of a running session: what you asked and what the agent answered, newest at the bottom.
struct AgentConversation: View {
    let session: AgentSession
    /// Sends an answer to the agent when an option of its last question is tapped; nil when the session cannot be written to.
    var onReply: ((String) -> Void)? = nil
    /// The composer under the conversation, which scrolls on behind it.
    var bottomBar: AnyView? = nil

    /// Without a transcript: the last prompt and reply the hooks reported.
    private var fallback: [AgentChatMessage] {
        var messages: [AgentChatMessage] = []
        if !session.lastPrompt.isEmpty { messages.append(AgentChatMessage(id: "p", fromUser: true, text: session.lastPrompt)) }
        if !session.lastReply.isEmpty { messages.append(AgentChatMessage(id: "r", fromUser: false, text: session.lastReply)) }
        return messages
    }

    var body: some View {
        TranscriptConversation(path: session.transcriptPath, author: session.name,
                               accent: AgentKind(agentName: session.name)?.color ?? NookTheme.iris,
                               working: session.status == .running, compactingSince: session.compactingSince,
                               fallback: fallback, onReply: onReply,
                               bottomBar: bottomBar, directory: session.cwd,
                               waitingOn: session.status == .waiting ? (session.approvalID != nil ? .approval : .question) : nil)
            .id(session.id)
    }
}

/// Sessions Nook runs itself (started here, taken over, or from the workspace), newest first. One you have not settled
/// stays however long ago it last ran, so a quiet chat never drops out of its folder; a settled one as long as earlier
/// sessions from transcripts (`AgentHistory.listDays`), so the "Settled" count grows with every session you settle. The
/// list pages through them (`InboxLayout.settledPage`). Selecting one shows it on the right, where you control it completely.
@MainActor
enum WorkspaceRunsSection {
    /// How long a settled session stays in the list after its last activity.
    static let settledLifetime = TimeInterval(AgentHistory.listDays) * 86_400

    static func recent(_ workspace: WorkspaceManager, finished: FinishedSessions? = nil, now: Date = Date()) -> [WorkspaceRun] {
        // The notch's ring and the Agents list ask on every redraw; the answer only changes with the sessions, your
        // settled marks, or (for how long a settled one stays) the clock, so it is kept until one of those moved.
        guard finished == nil else { return make(workspace, finished: finished ?? .shared, now: now) }
        let key = Memo.Key(runs: workspace.runs, settled: FinishedSessions.shared.keys,
                           minute: Int(now.timeIntervalSince1970 / 60))
        if let memo, memo.key == key { return memo.value }
        let value = make(workspace, finished: .shared, now: now)
        memo = Memo(key: key, value: value)
        return value
    }

    private struct Memo {
        struct Key: Equatable {
            let runs: [WorkspaceRun]
            let settled: Set<String>
            let minute: Int
        }
        let key: Key
        let value: [WorkspaceRun]
    }

    private static var memo: Memo?

    private static func make(_ workspace: WorkspaceManager, finished: FinishedSessions, now: Date) -> [WorkspaceRun] {
        // Sorted by position, and each session copied once into the result: the notch and the Agents list ask for this on
        // every redraw, and sorting and filtering the sessions themselves copied every one (a large struct) several times.
        // Working sessions first, newest first within each part: the newest-first order is kept per change of the list
        // (`RunTables.newest`), so this only splits it.
        let runs = workspace.runs
        let newest = workspace.tables.newest
        let order = newest.filter { runs[$0].status.isActive } + newest.filter { !runs[$0].status.isActive }
        var open: [WorkspaceRun] = []
        var settled: [WorkspaceRun] = []
        for index in order {
            let run = runs[index]
            if run.status.isActive || !finished.isSettled(FinishedSessions.key(run: run), lastActive: run.updatedAt) {
                open.append(run)
            } else if now.timeIntervalSince(run.updatedAt) < settledLifetime {
                settled.append(run)
            }
        }
        // A side chat is listed with its parent only (nested under it), never as a session of its own.
        return SideChat.listed(open + settled)
    }
}

/// Takes over an earlier conversation as a Nook session the moment it opens, so it works and looks like a session
/// started in Nook. While that runs, or when it cannot (`fallback`), the read-only view shows.
struct ImportedSession<Fallback: View>: View {
    @EnvironmentObject private var app: AppModel
    let session: PastSession
    @ViewBuilder let fallback: () -> Fallback
    @State private var failed = false

    var body: some View {
        if failed || !app.canContinueInNook(session) {
            fallback()
        } else if let taken = app.adoptedRun(for: session) {
            // Already taken over: straight on to its session, without reading anything.
            Color.clear
                .onAppear {
                    app.viewModel.continueSession(as: "run:" + taken.uuidString, from: app.viewModel.selectedAgentID)
                }
        } else {
            // The conversation as last read (kept in `TranscriptCache`) while the takeover runs, so the switch to the
            // session is from one conversation to the same one, not from a spinner. Not to be used meanwhile: what
            // you typed or sent there would go to the read-only session.
            fallback()
                .allowsHitTesting(false)
                .task(id: session.id) {
                    do { _ = try await app.continueInNook(session) } catch { failed = true }
                }
        }
    }
}
