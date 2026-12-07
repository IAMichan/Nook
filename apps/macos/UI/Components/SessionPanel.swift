import SwiftUI
import SystemConfiguration
import AppKit

/// App and file icons by path. `NSWorkspace.icon(forFile:)` asks Launch Services each time, and the menus and settings
/// rows that show icons redraw often.
enum FileIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    static func icon(_ path: String) -> NSImage {
        if let known = cache.object(forKey: path as NSString) { return known }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: path as NSString)
        return icon
    }
}

/// Where "Open in" opens a session's folder: Finder, Nook's terminal, an installed terminal app or an editor.
struct OpenInTarget: Identifiable, Hashable {
    static let finder = "com.apple.finder"
    static let nookTerminal = WorkspaceSettings.builtInTerminal

    let id: String
    let name: String
    let appURL: URL?

    /// Finder first, then Nook's own terminal, the terminal apps and the editors installed on this Mac.
    @MainActor
    static func available() -> [OpenInTarget] {
        var targets = [OpenInTarget(id: finder, name: "Finder", appURL: NSWorkspace.shared.urlForApplication(withBundleIdentifier: finder))]
        for choice in WorkspaceSettings.installed(WorkspaceSettings.terminalCandidates) + WorkspaceSettings.installed(WorkspaceSettings.editorCandidates) {
            let url = choice.bundleID == nookTerminal ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: choice.bundleID)
            let name = choice.bundleID == nookTerminal ? tr("agents.panel.nookTerminal") : choice.name
            targets.append(OpenInTarget(id: choice.bundleID, name: name, appURL: url))
        }
        return targets
    }

    /// The app's own icon; Nook's terminal has none, so it gets a symbol.
    @ViewBuilder
    var icon: some View {
        if let appURL {
            Image(nsImage: FileIcons.icon(appURL.path))
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
        } else {
            Image(icon: "terminal").font(NookTheme.font(12, .medium)).foregroundStyle(NookTheme.textSecondary)
        }
    }
}

/// What the session panels showed last, per folder (and per session Nook runs), so a session you switch back to shows
/// its panel straight away instead of filling it in row by row while git and the forge are asked again.
@MainActor
final class SessionPanelMemory {
    static let shared = SessionPanelMemory()

    /// The apps to open a folder in; the same for every folder, read once.
    var targets: [OpenInTarget] = []
    var machine = ""
    private var scripts: [String: [ProjectScript]] = [:]
    private var quick: [String: GitQuickState] = [:]

    func panel(_ directory: String, runID: UUID?) -> (scripts: [ProjectScript], quick: GitQuickState?) {
        (scripts[directory] ?? [], quick[Self.key(directory, runID)])
    }

    func remember(scripts found: [ProjectScript], for directory: String) {
        scripts[directory] = found
    }

    func remember(quick state: GitQuickState?, for directory: String, runID: UUID?) {
        quick[Self.key(directory, runID)] = state
    }

    private static func key(_ directory: String, _ runID: UUID?) -> String {
        runID.map { "run:" + $0.uuidString } ?? directory
    }
}

/// This Mac's name, as Finder shows it (Settings › General › Sharing). Read from the system configuration, which answers
/// at once; `Host.current()` resolves every host name and address first and can block for seconds.
enum MachineName {
    static let local: String = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
}

/// What you can do with a session at a glance: the machine it runs on, open its folder in the app you
/// use, run or add a project script, the branch it started from, the one git action its branch needs (with the others
/// behind the arrow), and what changed. Every git step is your click; the agent only writes the commit message and the
/// pull request.
struct SessionPanel: View {
    @EnvironmentObject private var app: AppModel
    private let workspace: WorkspaceManager
    @ObservedObject private var sessionChanges: SessionChanges
    @Environment(\.sessionPullRequest) private var linkedPullRequest
    @ObservedObject var model: FolderGitModel
    /// A session Nook runs: commit, push and pull request go through its workspace (and its agent writes the texts).
    let runID: UUID?
    let agentWorking: Bool
    let showChanges: () -> Void
    let close: () -> Void
    /// Beside the conversation: flat on the canvas like the tool panels, instead of the popover's own card.
    var docked = false
    /// The name of another project the session changed files in: the panel is then a section inside the session's own
    /// (`SessionProjectSection`), with only that checkout's branch, git action, changes and pull requests.
    var project: String? = nil
    /// Non-nil when this section represents an explicitly attached extra project that can be detached from the session.
    var onRemoveProject: (() -> Void)? = nil

    @AppStorage("agents.panel.openIn") private var openInID = OpenInTarget.finder
    @State private var targets: [OpenInTarget] = []
    @State private var machine = ""
    @State private var scripts: [ProjectScript] = []
    @State private var addingScript = false
    @State private var scriptName = ""
    @State private var scriptCommand = ""
    @State private var quick: GitQuickState?
    /// The step of an action this panel started (a push) that the workspace does not track.
    @State private var localProgress: String?
    @State private var confirmDefault: GitQuickAction?
    @State private var error: String?
    /// "Turn into project" with `git init`: asked first, since it writes a repository into the folder.
    @State private var askingGitInit = false
    @State private var registered = false
    /// The other projects a session Nook only sees changed files in (a session Nook runs keeps its own).
    @Environment(\.sessionOtherProjects) private var seenOtherProjects
    @ObservedObject private var pullRequestSync = PullRequestSync.shared
    /// The newest state of each pull request, so a merged one shows as merged before the next sync round.
    @ObservedObject private var pullRequestStatus = PullRequestStatusStore.shared
    /// The rows you turned off, by name; right-click the panel to choose.
    @AppStorage("agents.panel.hidden") private var hiddenRaw = ""
    /// The session's pull requests past the first few.
    /// More than one pull request folds under a header row, so the panel keeps its overview; remembered across sessions.
    @AppStorage("agents.panel.pullRequestsOpen") private var pullRequestsOpen = false

    init(model: FolderGitModel, runID: UUID?, agentWorking: Bool, showChanges: @escaping () -> Void,
         close: @escaping () -> Void, docked: Bool = false, project: String? = nil,
         onRemoveProject: (() -> Void)? = nil, workspace: WorkspaceManager = AppModel.shared.workspace) {
        self.workspace = workspace
        _sessionChanges = ObservedObject(wrappedValue: runID.map { workspace.sessionChanges(for: $0) } ?? workspace.folderGitChanges)
        self.model = model
        self.runID = runID
        self.agentWorking = agentWorking
        self.showChanges = showChanges
        self.close = close
        self.docked = docked
        self.project = project
        self.onRemoveProject = onRemoveProject
        // What this panel showed last time, so switching sessions shows it at once and keeps its height while it is read again.
        let known = SessionPanelMemory.shared.panel(model.directory, runID: runID)
        _targets = State(initialValue: SessionPanelMemory.shared.targets)
        _machine = State(initialValue: SessionPanelMemory.shared.machine)
        _scripts = State(initialValue: known.scripts)
        _quick = State(initialValue: known.quick)
    }

    private var directory: String { model.directory }
    /// The step of the git action under way here: kept by the workspace, so closing and opening the panel again (or
    /// another view of the same session) still shows it until it is done.
    private var progress: String? {
        if let localProgress { return localProgress }
        if let runID { return workspace.quickGitProgress(runID)?.step }
        return workspace.quickGitProgress(folder: model.root ?? directory)?.step
    }
    private var run: WorkspaceRun? { runID.flatMap { workspace.run($0) } }

    /// The checkouts of the other projects attached to or edited by the session, that still exist: each gets its own
    /// section here, so the git action is offered where the work is.
    private var otherProjects: [String] {
        guard project == nil else { return [] }
        let found = runID == nil ? seenOtherProjects : (run?.allOtherProjects ?? [])
        return found.filter { !SessionProjects.isSameProject($0, as: directory) && FileManager.default.fileExists(atPath: $0) }
    }

    /// The pull requests always in view; the rest wait behind a fold.
    private static let shownPullRequests = 2

    /// The rows that can be turned off, in the order they show.
    /// "usage" is the card under the panel (`SessionUsageCard`).
    private static let optionalRows = ["machine", "openIn", "scripts", "branch", "commit", "changes", "pullRequests", SessionUsageCard.row]

    private var hiddenRows: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }

    private func toggle(row: String) {
        var hidden = hiddenRows
        if !hidden.insert(row).inserted { hidden.remove(row) }
        hiddenRaw = hidden.sorted().joined(separator: ",")
    }

    /// The session's own pull requests, the same list as above its composer: its branch's, those of the branches it
    /// worked on before and the ones you linked, minus the ones you took off, open chains first, each with its newest
    /// status. Only the current branch's would drop a pull request as soon as the session moved on to a new branch.
    private var pullRequests: [PullRequestLink] {
        pullRequestSync.linked(run: runID, directory: directory, branch: model.status?.branch).map(\.link)
    }

    @ViewBuilder
    private var pullRequestRows: some View {
        let links = pullRequests
        let shown = links.prefix(Self.shownPullRequests)
        let rest = links.dropFirst(Self.shownPullRequests)
        ForEach(shown) { pullRequestRow($0) }
        if !rest.isEmpty {
            pullRequestFold(rest)
            if pullRequestsOpen { ForEach(rest) { pullRequestRow($0) } }
        }
    }

    /// The fold under the first pull requests: how many more, how many of those are still open, and a chevron.
    private func pullRequestFold(_ rest: ArraySlice<PullRequestLink>) -> some View {
        let open = rest.filter(\.state.isOpen).count
        return PanelRow(icon: symbol(PullRequestIcon.generic),
                        title: pullRequestsOpen ? tr("agents.panel.showLess") : tr("agents.panel.showMore", rest.count),
                        trailing: AnyView(HStack(spacing: NookTheme.Spacing.sm) {
                            if open > 0 { Text(tr("agents.panel.pullRequestsOpenCount", open)).font(NookTheme.TextStyle.detail) }
                            DisclosureChevron(open: pullRequestsOpen, size: 8.5, tint: nil, style: .vertical)
                        }),
                        action: { withAnimation(NookTheme.reveal) { pullRequestsOpen.toggle() } })
            .accessibilityValue(tr(pullRequestsOpen ? "agents.panel.unfolded" : "agents.panel.folded"))
    }

    private func pullRequestRow(_ link: PullRequestLink) -> some View {
        SessionPullRequestRow(link: link, glyph: glyph(link), runID: runID, directory: directory) {
            if let url = URL(string: link.url) { _ = app.openPullRequestLink(url, beside: true) }
        }
    }

    private func glyph(_ link: PullRequestLink) -> PullRequestBadge.Glyph {
        if link.conflicted, link.state.isOpen { return .conflict }
        switch link.state {
        case .draft: return .draft
        case .open: return .open
        case .merged: return .merged
        case .closed: return .closed
        }
    }

    /// Everything the panel can show; `compact` drops what you need least when the column is short.
    @ViewBuilder
    private func rows(compact: Bool) -> some View {
        let hidden = hiddenRows
        if let project {
            projectRow(project)
            if model.isRepository { gitRows(hidden) }
        } else {
            sessionRows(compact: compact, hidden: hidden)
        }
    }

    @ViewBuilder
    private func sessionRows(compact: Bool, hidden: Set<String>) -> some View {
        if !compact {
            if !hidden.contains("machine") { machineRow }
            if !hidden.contains("openIn") { openInRow }
        }
        if let runID, let run, !run.isRemote { addProjectRow(runID: runID, run: run) }
        scratchRow
        if !compact, !hidden.contains("scripts") { scriptRows }
        if model.isRepository {
            DropdownDivider()
            gitRows(hidden)
        }
        ForEach(otherProjects, id: \.self) { folder in
            let removable = runID != nil && (run?.attachedProjects.contains { SessionProjects.isSameProject($0, as: folder) } == true)
            SessionProjectSection(directory: folder, agentWorking: agentWorking, close: close,
                                  onRemove: removable ? { if let runID { workspace.removeExtraProject(runID, path: folder) } } : nil)
        }
    }

    /// Dropdown row at the top of the session panel, with the machine and "Open in", to attach or detach additional
    /// project folders mid-session. The attached projects show as their own sections further down.
    private func addProjectRow(runID: UUID, run: WorkspaceRun) -> some View {
        let attached = run.attachedProjects
        let primary = run.projectPath.isEmpty ? run.workingDirectory : run.projectPath
        return ComposerDropdown(width: 300, fillsWidth: true, scrolls: true) {
            SessionPanelAddProjectLabel()
        } content: {
            // Made only while the menu is open: it asks the disk about every project, and the panel is drawn again
            // whenever any session changes.
            let list = SessionProjectPicker.menu(settings: workspace.settings, history: workspace.runs.map(\.projectPath))
            SessionProjectPickerContent(
                primaryPath: primary,
                selected: attached,
                favorites: list.favorites,
                recent: list.recent,
                showPrimaryRow: true,
                onToggle: { workspace.toggleExtraProject(runID, path: $0) },
                onAddMultiple: { paths in
                    for path in paths { workspace.addExtraProject(runID, path: path) }
                }
            )
        }
    }

    @ViewBuilder
    private func gitRows(_ hidden: Set<String>) -> some View {
        if !hidden.contains("branch") { branchRow }
        if !hidden.contains("commit") { commitRow }
        if !hidden.contains("changes") { changesRow }
        if !hidden.contains("pullRequests") { pullRequestRows }
    }

    /// The heading of another project's section: its name, and where its checkout is.
    private func projectRow(_ name: String) -> some View {
        VStack(spacing: 0) {
            DropdownDivider()
            PanelRow(icon: symbol("folder"), title: name, detail: tr("agents.panel.otherProject"),
                     help: AgentPathFormat.tilde(directory),
                     menu: AnyView(Group {
                         Button(tr("button.openTerminalHere")) { done { app.openTerminal(in: directory) } }
                         Button(tr("agents.panel.copyPath")) { Pasteboard.copy(directory) }
                         if let onRemoveProject {
                             Divider()
                             Button(tr("ws.projects.remove"), role: .destructive) { onRemoveProject() }
                         }
                     }))
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Beside the conversation the column can be short: the panel then keeps to the session's own work.
            if docked && project == nil {
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 0) { rows(compact: false) }
                    VStack(alignment: .leading, spacing: 0) { rows(compact: true) }
                }
            } else {
                rows(compact: false)
            }
            if let confirmDefault { defaultBranchConfirmation(confirmDefault) }
            // A failed action shows as a toast; this is only the script form's own problem.
            if let message = error {
                InlineErrorText(message)
                    .padding(.horizontal, 10)
                    .padding(.vertical, NookTheme.Spacing.sm)
            }
        }
    }

    /// The panel with its own padding, card and menu of rows; a section for another project sits inside the session's
    /// panel and takes those from it.
    @ViewBuilder
    private var framed: some View {
        if project != nil {
            content
        } else {
            content
                .padding(NookTheme.Spacing.md)
                .frame(width: docked ? nil : 300, alignment: .leading)
                .frame(maxWidth: docked ? .infinity : nil, alignment: .leading)
                .background(docked ? Color.clear : DropdownStyle.panel)
                .contextMenu {
                    ForEach(Self.optionalRows, id: \.self) { row in
                        Button { toggle(row: row) } label: {
                            if hiddenRows.contains(row) { Text(tr("agents.panel.row." + row)) } else { Label(tr("agents.panel.row." + row), icon: "checkmark") }
                        }
                    }
                }
        }
    }

    var body: some View {
        framed
        .task(id: directory) {
            let folder = directory
            // Git first: it decides most of the panel. The rest reads alongside it.
            async let git: Void = model.refresh()
            async let found = Task.detached(priority: .utility) { ProjectScripts.load(folder: folder) }.value
            if SessionPanelMemory.shared.targets.isEmpty { SessionPanelMemory.shared.targets = OpenInTarget.available() }
            if SessionPanelMemory.shared.machine.isEmpty {
                SessionPanelMemory.shared.machine = await Task.detached(priority: .utility) { MachineName.local }.value
            }
            if targets != SessionPanelMemory.shared.targets { targets = SessionPanelMemory.shared.targets }
            if machine != SessionPanelMemory.shared.machine { machine = SessionPanelMemory.shared.machine }
            let loaded = await found
            if scripts != loaded { scripts = loaded }
            SessionPanelMemory.shared.remember(scripts: loaded, for: folder)
            await git
        }
        .onChange(of: quick) { _, now in SessionPanelMemory.shared.remember(quick: now, for: directory, runID: runID) }
        // Looked at again whenever git does (after a turn, a commit, a refresh), and when the conversation links a new
        // pull request: an agent that pushed and then opened one changed nothing in git.
        .task(id: PanelLook(git: runID.flatMap { workspace.git[$0]?.updated }, link: linkedPullRequest)) {
            guard runID != nil, progress == nil else { return }
            await readState()
        }
        // A session Nook only sees: looked at again whenever its folder's git status changes, or its conversation links one.
        .task(id: PanelLook(git: runID == nil ? model.status : nil, link: linkedPullRequest)) {
            guard runID == nil, progress == nil else { return }
            await readState()
        }
        // A pushed branch without a pull request: asked again every minute, for one opened where Nook does not see it
        // (on the forge's site, or by a tool that printed no link).
        .task(id: awaitsPullRequest) {
            guard awaitsPullRequest else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled, progress == nil { await readState() }
            }
        }
    }

    /// What makes the panel look at the branch again: what git reported, and the conversation's pull request link.
    private struct PanelLook<Git: Equatable>: Equatable {
        let git: Git?
        let link: URL?
    }

    private var awaitsPullRequest: Bool {
        guard let quick else { return false }
        return quick.hasUpstream && quick.aheadOfBase > 0 && !quick.isDefaultBranch && !quick.hasOpenPullRequest && !quick.pullRequestLanded
    }

    /// The button's state, for the session Nook runs or the folder of one it only sees. A pull request link the
    /// conversation shows for the first time is asked about at once, not after the minute a lookup is kept.
    private func readState() async {
        if let linkedPullRequest { workspace.pullRequestLinked(linkedPullRequest) }
        if let runID {
            quick = await workspace.quickGitState(runID, linked: linkedPullRequest)
        } else {
            await readFolderState()
        }
    }

    // MARK: Machine and folder

    private var machineRow: some View {
        PanelRow(icon: symbol("laptopcomputer"),
                 title: machine.isEmpty ? "Mac" : machine,
                 help: AgentPathFormat.tilde(directory),
                 menu: AnyView(Group {
                     Button(tr("button.openTerminalHere")) { done { app.openTerminal(in: directory) } }
                     Button(tr("agents.panel.copyPath")) { Pasteboard.copy(directory) }
                 }),
                 menuSymbol: "folder")
    }

    private var openInRow: some View {
        let target = targets.first { $0.id == openInID } ?? targets.first
        // A grey symbol like every other row; the app icons stay in the menu, where they help you pick.
        return PanelRow(icon: symbol(target?.id == "com.apple.finder" || target == nil ? "folder" : "arrow.up.forward.app"),
                        title: tr("agents.panel.openIn", target?.name ?? "Finder"),
                        disabledReason: FileManager.default.fileExists(atPath: directory) ? nil : tr("ws.inspector.worktreeRemoved"),
                        action: { if let target { open(target) } },
                        menu: AnyView(Group {
                            ForEach(targets) { option in
                                Button {
                                    openInID = option.id
                                    open(option)
                                } label: {
                                    if option.id == target?.id { Label(option.name, icon: "checkmark") } else { Text(option.name) }
                                }
                            }
                        }))
    }

    private func open(_ target: OpenInTarget) {
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        done {
            switch target.id {
            case OpenInTarget.finder: NSWorkspace.shared.open(url)
            case OpenInTarget.nookTerminal: app.openTerminal(in: directory)
            default:
                guard let appURL = target.appURL else { return }
                NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    // MARK: Project scripts

    @ViewBuilder
    private var scriptRows: some View {
        ForEach(scripts) { script in
            PanelRow(icon: symbol("play"), title: script.name, help: script.command, action: { runScript(script) })
        }
        if addingScript {
            scriptForm
        } else {
            PanelRow(icon: symbol("plus"), title: tr("agents.panel.addScript"), help: tr("agents.panel.addScriptHelp"),
                     disabledReason: directory.isEmpty ? tr("ws.inspector.noRepo") : nil,
                     action: { addingScript = true })
        }
    }

    private var scriptForm: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            TextField(tr("agents.panel.scriptName"), text: $scriptName)
                .textFieldStyle(.roundedBorder)
            TextField(tr("agents.panel.scriptCommand"), text: $scriptCommand)
                .textFieldStyle(.roundedBorder)
                .font(NookTheme.TextStyle.code)
                .onSubmit(saveScript)
            HStack(spacing: NookTheme.Spacing.sm) {
                Text(tr("agents.panel.scriptFile"))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                SmallGhostButton(title: tr("button.cancel")) { resetScriptForm() }
                SmallPrimaryButton(title: tr("agents.panel.scriptSave"), action: saveScript)
                    .disabled(scriptCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .font(NookTheme.TextStyle.body)
        .padding(NookTheme.Spacing.md)
    }

    private func saveScript() {
        let name = scriptName, command = scriptCommand, folder = directory
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            do {
                let (found, project) = try await Task.detached(priority: .userInitiated) { () throws -> ([ProjectScript], String) in
                    try ProjectScripts.add(name: name, command: command, folder: folder)
                    return (ProjectScripts.load(folder: folder), ProjectScriptTrust.projectKey(folder: folder))
                }.value
                // A command you typed yourself is yours: it may run by itself in this project (`ProjectScriptTrust`).
                ProjectScriptTrust.shared.approve([command], project: project)
                scripts = found
                SessionPanelMemory.shared.remember(scripts: found, for: folder)
                error = nil
                resetScriptForm()
            } catch let failure {
                error = failure.localizedDescription
            }
        }
    }

    private func resetScriptForm() {
        addingScript = false
        scriptName = ""
        scriptCommand = ""
    }

    /// In a terminal of its own in the session's folder; a script that serves a page opens it in Nook's browser.
    private func runScript(_ script: ProjectScript) {
        done { app.openTerminal(in: directory, command: script.command, title: script.name) }
        guard script.autoOpenPreview, let url = script.previewURL else { return }
        let browser = SessionBrowsers.shared.store(BrowserSession(run: runID, directory: directory))
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            browser.go(url.absoluteString)
        }
    }

    // MARK: Branch

    /// "From origin/main": what the branch started from (or compares against), with the branches to switch to.
    private var branchRow: some View {
        let branch = model.status?.branch
        let base = run?.baseBranch ?? model.base
        let title = branch ?? tr("agents.git.detached")
        var trailing: String?
        if let status = model.status, status.upstream != nil, status.ahead + status.behind > 0 {
            trailing = "↑\(status.ahead) ↓\(status.behind)"
        }
        return PanelRow(icon: symbol("arrow.triangle.branch"), title: title,
                        trailing: trailing.map { AnyView(Text($0).font(NookTheme.mono(11))) },
                        help: base.flatMap { $0 == branch ? nil : tr("agents.panel.from", $0) },
                        menu: AnyView(Group {
                            Section(tr("agents.panel.switchBranch")) {
                                ForEach(model.branches, id: \.self) { name in
                                    Button {
                                        model.checkout(name)
                                    } label: {
                                        if name == branch { Label(name, icon: "checkmark") } else { Text(name) }
                                    }
                                }
                            }
                            .disabled(agentWorking || model.working || model.branches.count < 2)
                            if let branch {
                                Divider()
                                Button(tr("agents.panel.copyBranch")) { Pasteboard.copy(branch) }
                            }
                            if agentWorking {
                                Divider()
                                Text(tr("agents.git.lockedWhileWorking"))
                            }
                        }))
    }

    // MARK: Commit, push, pull request

    /// The same button for every session: one Nook runs goes through its workspace, one it only sees (started in a
    /// terminal or the Claude desktop app) through its folder.
    private var commitRow: some View {
        let active = runID == nil ? agentWorking : run?.status.isActive == true
        let files = runID.flatMap { workspace.git[$0]?.status?.files } ?? model.files
        // The changes listed below count, also when the button's own read of the branch is a moment older.
        let state = quick.map { var state = $0; state.hasChanges = state.hasChanges || !files.isEmpty; return state }
        let resolved: (action: GitQuickAction?, reason: String?)
        switch state.map(GitQuickResolver.resolve) {
        case .success(let found)?: resolved = (found, nil)
        case .failure(let why)?: resolved = (nil, tr(why.key))
        case nil: resolved = (nil, tr("agents.git.noChanges"))
        }
        let action = resolved.action
        let reason = active ? tr("ws.error.busy") : resolved.reason
        let destination = state.flatMap { state in action.flatMap { GitQuickResolver.destinationKey(state, action: $0) } }.map { tr($0) }
        let alternatives = state.map(GitQuickResolver.alternatives) ?? []
        let behind = (quick?.behind ?? 0) > 0
        return PanelRow(icon: progress != nil ? AnyView(ProgressView().controlSize(.mini)) : symbol(action.map(Self.actionSymbol) ?? "checkmark.circle"),
                        title: progress ?? action.map { tr($0.labelKey) } ?? tr("ws.quick.commit"),
                        detail: progress == nil ? (action == nil ? reason : destination) : nil,
                        disabledReason: progress ?? (action == nil || active ? reason : nil),
                        action: { if let action { start(action) } },
                        menu: AnyView(Group {
                            ForEach(alternatives, id: \.labelKey) { other in
                                Button(tr(other.labelKey)) { start(other) }
                                    .disabled(active || progress != nil)
                            }
                            if !alternatives.isEmpty { Divider() }
                            Button(tr("ws.git.commit")) { open(commit: true) }
                                .disabled(files.isEmpty || active)
                            Button(tr("ws.git.push")) { push() }
                                .disabled(active || progress != nil || model.status?.detached == true)
                            Button(tr("ws.git.pullRequest")) { open(commit: false) }
                                .disabled(active)
                            Button(tr("ws.quick.pull")) { perform(.pull) }
                                .disabled(active || progress != nil || !behind)
                        }))
    }

    /// The commit or pull request sheet: of the session Nook runs, else of the repository it works in.
    private func open(commit: Bool) {
        if let runID {
            done { app.viewModel.open(commit ? .commit(runID) : .pullRequest(runID)) }
        } else if let root = model.root {
            done { app.viewModel.open(commit ? .folderCommit(root) : .folderPullRequest(root)) }
        }
    }

    /// The button's state for a session Nook only sees, read in its repository root.
    private func readFolderState() async {
        guard let root = model.root, let status = model.status else { quick = nil; return }
        quick = await workspace.quickGitState(folder: root, status: status)
    }

    private static func actionSymbol(_ action: GitQuickAction) -> String {
        switch action {
        case .commit: return "checkmark.circle"
        case .commitPush, .push: return "arrow.up.circle"
        case .commitPushPR, .pushPR, .createPR: return PullRequestIcon.generic
        case .branchCommitPushPR, .branchPushPR: return "arrow.triangle.branch"
        case .pull: return "arrow.down.circle"
        }
    }

    private func start(_ action: GitQuickAction) {
        // A new branch never lands on the default one, so it needs no confirmation.
        if quick?.isDefaultBranch == true && action.pushes && !action.startsBranch { confirmDefault = action } else { perform(action) }
    }

    private func perform(_ action: GitQuickAction) {
        let root = model.root
        guard runID != nil || root != nil else { return }
        confirmDefault = nil
        localProgress = tr(action.labelKey)
        Task {
            do {
                // A pull request it made stays put in the tray above the composer.
                let link: URL?
                if let runID {
                    link = try await workspace.performQuickGit(runID, action, progress: { _ in localProgress = nil })
                } else {
                    link = try await workspace.performQuickGit(folder: root ?? directory, action, progress: { _ in localProgress = nil })
                }
                ToastCenter.shared.gitQuick(action, result: .success(link), run: runID)
            } catch let failure {
                ToastCenter.shared.gitQuick(action, result: .failure(failure))
            }
            await finish()
        }
    }

    private func push() {
        guard let runID else { return perform(.push) }
        localProgress = tr("ws.quick.pushing")
        Task {
            do {
                try await workspace.push(runID)
                ToastCenter.shared.gitQuick(.push, result: .success(nil))
            } catch let failure {
                ToastCenter.shared.gitQuick(.push, result: .failure(failure))
            }
            await finish()
        }
    }

    /// After an action: read git again, for the button and the rest of the panel.
    private func finish() async {
        localProgress = nil
        await model.refresh()
        if let runID { quick = await workspace.quickGitState(runID, linked: linkedPullRequest) } else { await readFolderState() }
    }

    /// Pushing to the default branch asks first, right here in the panel.
    private func defaultBranchConfirmation(_ action: GitQuickAction) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Text(tr("ws.quick.defaultMessage", quick?.branch ?? ""))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: NookTheme.Spacing.sm) {
                Spacer(minLength: 0)
                SmallGhostButton(title: tr("button.cancel")) { confirmDefault = nil }
                SmallPrimaryButton(title: tr("ws.quick.confirm")) { perform(action) }
            }
        }
        .padding(NookTheme.Spacing.md)
    }

    // MARK: Changes

    private var changesRow: some View {
        // What the branch changed since its base, committed work included, like the header's counts and the panel it
        // opens; a session's own status (only what is uncommitted) when that could not be read.
        let files = model.changes.isEmpty ? (runID.flatMap { workspace.git[$0]?.status?.files } ?? []) : model.changes
        let added = files.compactMap(\.added).reduce(0, +)
        let removed = files.compactMap(\.removed).reduce(0, +)
        return PanelRow(icon: symbol("plus.forwardslash.minus"),
                        title: files.isEmpty ? tr("agents.panel.changes") : tr("agents.git.changes", files.count),
                        trailing: AnyView(HStack(spacing: 5) {
                            Text("+\(added)").foregroundStyle(added > 0 ? NookTheme.diffAdded : NookTheme.textTertiary)
                            Text("−\(removed)").foregroundStyle(removed > 0 ? NookTheme.diffRemoved : NookTheme.textTertiary)
                        }.font(NookTheme.mono(11.5))),
                        disabledReason: files.isEmpty ? tr("agents.git.noChanges") : nil,
                        action: { done(showChanges) })
    }

    // MARK: Helpers

    // MARK: A session without a project

    /// A session started with "No project" (`ScratchProjects`): keep its folder as a regular project, a favorite in the
    /// new-session composer, and optionally make it a git repository so branches and diffs work there.
    @ViewBuilder
    private var scratchRow: some View {
        if ScratchProjects.isScratch(directory) {
            let isProject = registered || workspace.settings.isFavoriteProject(directory)
            if !isProject || !model.isRepository {
                PanelRow(icon: symbol("folder.badge.plus"),
                         title: tr(isProject ? "agents.scratch.gitInit" : "agents.scratch.turnIntoProject"),
                         help: tr("agents.scratch.help"),
                         action: { if isProject { askingGitInit = true } else { registerScratch() } },
                         menu: isProject || model.isRepository ? nil
                            : AnyView(Button(tr("agents.scratch.withGit")) { askingGitInit = true }))
                    .confirmationDialog(tr("agents.scratch.gitInitQuestion"), isPresented: $askingGitInit, titleVisibility: .visible) {
                        Button(tr("agents.scratch.gitInitConfirm")) { initGit() }
                        Button(tr("button.cancel"), role: .cancel) {}
                    } message: {
                        Text(tr("agents.scratch.gitInitDetail", AgentPathFormat.tilde(directory)))
                    }
            }
        }
    }

    private func registerScratch() {
        if !workspace.settings.isFavoriteProject(directory) { workspace.settings.toggleFavoriteProject(directory) }
        workspace.settings.rememberProject(directory)
        registered = true
        ToastCenter.shared.success(tr("agents.scratch.registered"))
    }

    private func initGit() {
        let folder = directory
        Task {
            do {
                guard let git = GitService.shared else { throw GitError(tr("ws.error.noGit")) }
                try await Task.detached(priority: .userInitiated) { try git.initRepository(folder) }.value
                if !registered && !workspace.settings.isFavoriteProject(folder) { registerScratch() }
                await model.refresh()
                if let runID { workspace.refreshGit(runID) }
                ToastCenter.shared.success(tr("agents.scratch.gitInitDone"))
            } catch let failure {
                ToastCenter.shared.error(failure, title: tr("agents.scratch.gitInitFailed"))
            }
        }
    }

    private func symbol(_ name: String) -> AnyView {
        AnyView(NookSymbol(name, size: 13).font(NookTheme.font(12, .medium)).foregroundStyle(NookTheme.textSecondary))
    }

    /// Closes the panel, then does what was asked (a notch task or another app takes over from here).
    private func done(_ action: () -> Void) {
        close()
        action()
    }
}

/// One line of the session panel: an icon, a title (with an optional grey line under it) and something on the right.
/// With an action the line is a button; the arrow after the thin divider holds the alternatives. Without an action the
/// whole line opens those alternatives.
private struct PanelRow: View {
    let icon: AnyView
    let title: String
    var detail: String? = nil
    var trailing: AnyView? = nil
    var iconWidth: CGFloat = 20
    var help: String? = nil
    var disabledReason: String? = nil
    var action: (() -> Void)? = nil
    var menu: AnyView? = nil
    /// The mark at the end of the line that opens `menu`.
    var menuSymbol = "chevron.down"
    @State private var hovering = false

    private var enabled: Bool { disabledReason == nil }

    var body: some View {
        HStack(spacing: 0) {
            if let action {
                Button(action: action) { content }
                    .buttonStyle(.nookPlain)
                    .disabled(!enabled)
                    .opacity(enabled ? 1 : 0.55)
                if let menu {
                    Menu { menu } label: { chevron.frame(width: 30, height: 34).contentShape(Rectangle()) }
                        .composerMenu()
                        .accessibilityLabel(tr("a11y.more"))
                }
            } else if let menu {
                Menu { menu } label: {
                    HStack(spacing: 0) {
                        content
                        chevron.frame(width: 30, height: 34)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .menuStyle(.nookButton)
                .buttonStyle(.nookPlain)
                .menuIndicator(.hidden)
                .frame(maxWidth: .infinity)
            } else {
                content.opacity(enabled ? 1 : 0.55)
            }
        }
        .roundedBackground(hovering && enabled ? DropdownStyle.hover : .clear, radius: NookTheme.Radius.card)
        .onHover { hovering = $0 }
        .nookTip(disabledReason ?? help ?? "")
    }

    private var content: some View {
        HStack(spacing: 10) {
            icon.frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(NookTheme.TextStyle.body)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if let trailing { trailing.foregroundStyle(NookTheme.textTertiary) }
        }
        .padding(.leading, 10)
        .padding(.trailing, NookTheme.Spacing.md)
        .frame(minHeight: 34)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var chevron: some View {
        Image(icon: menuSymbol)
            .font(NookTheme.font(menuSymbol == "chevron.down" ? 10 : 12, menuSymbol == "chevron.down" ? .semibold : .medium))
            .foregroundStyle(NookTheme.textSecondary)
    }
}

/// Another project attached to or edited by the session, as a section of its panel: that checkout's branch, the git
/// action it needs, its changes and pull requests, read from its own folder.
struct SessionProjectSection: View {
    @EnvironmentObject private var app: AppModel
    private var workspace: WorkspaceManager { AppModel.shared.workspace }
    @StateObject private var model: FolderGitModel
    let agentWorking: Bool
    let close: () -> Void
    let onRemove: (() -> Void)?

    init(directory: String, agentWorking: Bool, close: @escaping () -> Void, onRemove: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: FolderGitModel.make(directory: directory))
        self.agentWorking = agentWorking
        self.close = close
        self.onRemove = onRemove
    }

    var body: some View {
        let folder = model.directory
        let settings = workspace.settings
        SessionPanel(model: model, runID: nil, agentWorking: agentWorking,
                     showChanges: { app.viewModel.open(.folderChanges(model.root ?? folder)) }, close: close, docked: true,
                     project: settings.projectDisplayName(SessionProjects.root(of: folder) ?? folder),
                     onRemoveProject: onRemove)
            .task(id: "\(folder)|\(agentWorking)") { await model.follow(agentWorking: agentWorking) }
    }
}

/// Label row matching `PanelRow` styling used as the trigger for attaching extra projects inside `SessionPanel`.
private struct SessionPanelAddProjectLabel: View {
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(icon: "folder.badge.plus")
                .font(NookTheme.font(13, .medium))
                .foregroundStyle(NookTheme.textSecondary)
                .frame(width: 20)
            Text(tr("ws.projects.add"))
                .font(NookTheme.TextStyle.body)
                .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: NookTheme.Spacing.md)
        }
        .padding(.leading, 10)
        .padding(.trailing, NookTheme.Spacing.md)
        .frame(minHeight: 34)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(hovering ? DropdownStyle.hover : .clear, radius: NookTheme.Radius.card)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
