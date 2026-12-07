import SwiftUI
import AppKit

/// Git as seen from the folder a session works in, for any session: one Nook runs, one in a terminal, or an earlier
/// one. Reads the branch, the changes and what is not pushed yet, and and switches branches on request.
@MainActor
final class FolderGitModel: ObservableObject {
    @Published private(set) var status: GitStatus?
    @Published private(set) var branches: [String] = []
    @Published private(set) var remotes: [String] = []
    /// What the branch compares against: the remote's default branch ("origin/main"), else the local one.
    @Published private(set) var base: String?
    /// What the branch changed since it left `base`: commits not yet merged (pushed or not) and the working tree.
    @Published private(set) var changes: [GitFileChange] = []
    /// The commit `changes` compare against; nil when only the working tree counts.
    private var comparedTo: String?
    /// The repository root; git reports paths relative to it, so everything runs there.
    @Published private(set) var root: String?
    @Published private(set) var working = false
    @Published var error: String?

    let directory: String
    /// Resolved off the main thread in `refresh()`; creating the model must never spawn a process.
    private var git: GitService?

    /// What only changes when refs move (the root, branches, remotes, the base and where the branch left it). Reused
    /// between refreshes while the branch, its upstream, its commits and ahead/behind stay the same, for at most
    /// `refsMaxAge`: a refresh then starts four git processes (the commits, status and the diffs) instead of about ten.
    /// The commits are in the key because a merge moves the split point without changing ahead/behind once it is pushed.
    private struct Refs: Sendable {
        var root: String
        var key: String
        var at: Date
        var branches: [String]
        var remotes: [String]
        var base: String?
        var comparedTo: String?
    }
    private var refs: Refs?
    private static let refsMaxAge: TimeInterval = 60

    /// What the last model of a folder read, so a session you switch back to shows its branch, changes and panel at
    /// once (and takes the same height) while the refresh brings it up to date, instead of filling in row by row.
    private struct Snapshot: Sendable {
        var root: String?
        var status: GitStatus?
        var branches: [String]
        var remotes: [String]
        var base: String?
        var changes: [GitFileChange]
        var comparedTo: String?
        var refs: Refs?
    }
    private static let snapshots = SnapshotStore()

    /// Locked rather than main-actor bound, so the cache itself can be read from any thread.
    private final class SnapshotStore: @unchecked Sendable {
        private let lock = NSLock()
        private var byDirectory: [String: Snapshot] = [:]
        private var order: [String] = []
        private let limit = 24

        func get(_ directory: String) -> Snapshot? {
            lock.lock(); defer { lock.unlock() }
            return byDirectory[directory]
        }

        func set(_ snapshot: Snapshot, for directory: String) {
            lock.lock(); defer { lock.unlock() }
            byDirectory[directory] = snapshot
            order.removeAll { $0 == directory }
            order.append(directory)
            while order.count > limit { byDirectory[order.removeFirst()] = nil }
        }
    }

    /// The refresh under way: the session panel and the branch button ask together as a session opens, and share it.
    private var refreshing: Task<Void, Never>?

    /// For a view's `StateObject`: SwiftUI makes it on the main thread, from an autoclosure the compiler does not see as
    /// main-actor bound.
    nonisolated static func make(directory: String) -> FolderGitModel {
        MainActor.assumeIsolated { FolderGitModel(directory: directory) }
    }

    init(directory: String) {
        self.directory = directory
        if let known = Self.snapshots.get(directory) {
            _root = Published(initialValue: known.root)
            _status = Published(initialValue: known.status)
            _branches = Published(initialValue: known.branches)
            _remotes = Published(initialValue: known.remotes)
            _base = Published(initialValue: known.base)
            _changes = Published(initialValue: known.changes)
            comparedTo = known.comparedTo
            refs = known.refs
        }
    }

    var isRepository: Bool { root != nil && status != nil }
    /// What is not committed yet.
    var files: [GitFileChange] { status?.files ?? [] }
    var added: Int { changes.compactMap(\.added).reduce(0, +) }
    var removed: Int { changes.compactMap(\.removed).reduce(0, +) }

    /// Reads the folder's git state again. `urgent`: someone is looking at the result (a panel that just opened), so the
    /// slower second half (branches, the base comparison) runs at user-initiated priority instead of in the background,
    /// where the polling in `follow` keeps it.
    func refresh(urgent: Bool = false) async {
        if let refreshing { return await refreshing.value }
        let task = Task { await read(priority: urgent ? .userInitiated : .utility) }
        refreshing = task
        await task.value
        refreshing = nil
    }

    /// Keeps the folder current until the task that runs it ends. Nothing is read while nobody is at the Mac or its
    /// displays sleep; the first tick back catches up.
    func follow(agentWorking: Bool) async {
        while !Task.isCancelled {
            let monitor = EnergyMonitor.shared
            if !monitor.signals.idle { await refresh() }
            let seconds = FolderGitPace.interval(agentWorking: agentWorking, isRepository: isRepository,
                                                 slowdown: monitor.plan.slowdown)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    private func read(priority: TaskPriority) async {
        if git == nil { git = await Task.detached(priority: priority) { GitService.shared }.value }
        guard let git, !directory.isEmpty, FileManager.default.fileExists(atPath: directory) else {
            root = nil
            status = nil
            changes = []
            return
        }
        let directory = directory
        let cached = refs.flatMap { Date().timeIntervalSince($0.at) < Self.refsMaxAge ? $0 : nil }
        // First the root and the status, published at once: they decide whether the branch, commit and changes rows
        // show at all, and the branches, the base comparison and the diffs below can take seconds in a large repository.
        let first = await Task.detached(priority: .userInitiated) { () -> (root: String, status: GitStatus?, key: String)? in
            guard let root = cached?.root ?? git.repositoryRoot(for: directory) else { return nil }
            let status = try? git.status(root)
            let commits = git.headCommits(root).joined(separator: ",")
            let key = status.map { "\($0.branch ?? "")|\($0.upstream ?? "")|\($0.ahead)|\($0.behind)|\($0.detached)|\(commits)" } ?? ""
            return (root, status, key)
        }.value
        guard let first else {
            refs = nil
            if root != nil { root = nil }
            if status != nil { status = nil }
            if !branches.isEmpty { branches = [] }
            if !remotes.isEmpty { remotes = [] }
            if base != nil { base = nil }
            if !changes.isEmpty { changes = [] }
            comparedTo = nil
            Self.snapshots.set(Snapshot(root: nil, status: nil, branches: [], remotes: [], base: nil, changes: [],
                                        comparedTo: nil, refs: nil), for: directory)
            return
        }
        if root != first.root { root = first.root }
        if status != first.status { status = first.status }
        let result = await Task.detached(priority: priority) { () -> (branches: [String], remotes: [String], base: String?, changes: [GitFileChange], comparedTo: String?, refs: Refs?) in
            let root = first.root, status = first.status, key = first.key
            let refs: Refs
            if let cached, cached.root == root, cached.key == key, status != nil {
                refs = cached
            } else {
                let local = (try? git.branches(root))?.local ?? []
                let remotes = git.remotes(root)
                // Against where the branch left its base (else its upstream), so committed and merged work still counts;
                // the session's row counts the same way (`WorkspaceManager.refreshGit`).
                let comparison = status.map { git.branchComparison(root, status: $0, remotes: remotes) }
                refs = Refs(root: root, key: key, at: Date(), branches: local, remotes: remotes, base: comparison?.base,
                            comparedTo: comparison?.point)
            }
            let changes = refs.comparedTo.flatMap { ref in status.flatMap { try? git.changes(root, since: ref, status: $0) } }
            return (refs.branches, refs.remotes, refs.base, changes ?? status?.files ?? [], changes == nil ? nil : refs.comparedTo,
                    status == nil ? nil : refs)
        }.value
        refs = result.refs
        let sorted = result.branches.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if branches != sorted { branches = sorted }
        if remotes != result.remotes { remotes = result.remotes }
        if base != result.base { base = result.base }
        if changes != result.changes { changes = result.changes }
        comparedTo = result.comparedTo
        Self.snapshots.set(Snapshot(root: root, status: status, branches: branches, remotes: remotes, base: base,
                                    changes: changes, comparedTo: comparedTo, refs: refs), for: directory)
    }

    func checkout(_ branch: String) {
        guard let git, let root, !working, branch != status?.branch else { return }
        perform(done: tr("ws.git.checkedOut", branch), failed: tr("ws.git.checkoutFailed", branch)) {
            try git.checkout(root, branch: branch)
        }
    }

    func diff(_ file: GitFileChange, options: DiffReadOptions = .standard) async throws -> String {
        guard let git, let root else { throw GitError(tr("ws.error.noGit")) }
        let ref = file.kind == .untracked ? nil : comparedTo
        return try await Task.detached(priority: .userInitiated) {
            guard let ref else { return try git.diff(root, file: file, ignoreWhitespace: options.ignoreWhitespace) }
            return try git.diff(root, path: file.path, from: ref, to: nil, ignoreWhitespace: options.ignoreWhitespace)
        }.value
    }

    /// Runs a git action off the main thread and reports how it went as a toast; a failure also marks the button.
    private func perform(done: String, failed: String, _ action: @escaping @Sendable () throws -> Void) {
        working = true
        error = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try action() }.value
                ToastCenter.shared.success(done)
            } catch let failure {
                error = failure.localizedDescription
                ToastCenter.shared.error(failure, title: failed)
            }
            working = false
            // A checkout or push moves refs: read them again.
            refs = nil
            await refresh()
        }
    }
}

/// Top right in a session: the branch and what changed ("agents-cleanup +29 −12"). Opens the session panel: the
/// machine, open the folder in an app, project scripts, the base branch, the git action the branch needs, the changes.
struct FolderGitButton: View {
    @StateObject private var model: FolderGitModel
    /// A session Nook runs: its commit, push and pull request go through the workspace.
    let runID: UUID?
    /// While the agent works in this folder Nook does not switch its branch underneath it.
    let agentWorking: Bool
    /// Shows the changes; for sessions Nook runs this opens its own review, otherwise the folder's.
    let showChanges: () -> Void
    /// Called after a push or branch switch, so a session Nook runs can refresh its own view of git.
    var onChange: (() -> Void)? = nil
    /// Whose context and limits the ring at the end of the button shows, and the popover under the session panel.
    var usage: SessionUsageSource = .none
    @State private var open = false
    /// With room beside the conversation the session panel stays open on the right (`DockedSessionPanel`); this
    /// button, which opens it as a popover, steps aside.
    @Environment(\.sessionPanelDocked) private var docked

    init(directory: String, runID: UUID? = nil, agentWorking: Bool, usage: SessionUsageSource = .none,
         showChanges: @escaping () -> Void, onChange: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: FolderGitModel.make(directory: directory))
        self.runID = runID
        self.agentWorking = agentWorking
        self.usage = usage
        self.showChanges = showChanges
        self.onChange = onChange
    }

    var body: some View {
        Group {
            if !model.directory.isEmpty, !docked {
                HStack(spacing: 0) {
                    Button { open.toggle() } label: {
                        if model.isRepository {
                            label(icon: "arrow.triangle.branch", text: model.status?.branch ?? tr("agents.git.detached"))
                        } else {
                            label(icon: "folder", text: (model.directory as NSString).lastPathComponent)
                        }
                    }
                    .buttonStyle(.nookPlain)
                    .nookTip(model.error ?? "")
                    .popover(isPresented: $open, arrowEdge: .bottom) {
                        // The same panel as docked, with its usage under it.
                        VStack(alignment: .leading, spacing: 0) {
                            SessionPanel(model: model, runID: runID, agentWorking: agentWorking, showChanges: showChanges) { open = false }
                            SessionUsageCard(source: usage, divided: true)
                        }
                        .frame(width: PanelLayout.sessionPanel)
                        .background(DropdownStyle.panel)
                    }
                    // The counts open the changes themselves.
                    if model.isRepository, !model.changes.isEmpty {
                        ToolbarGroupDivider()
                        Button(action: showChanges) {
                            HStack(spacing: NookTheme.Spacing.sm) {
                                // Neutral counts in the header; the diff itself keeps its colors.
                                Text("+\(model.added)").foregroundStyle(NookTheme.textTertiary)
                                Text("−\(model.removed)").foregroundStyle(NookTheme.textTertiary)
                            }
                            .font(NookTheme.TextStyle.label)
                            .padding(.horizontal, NookTheme.Spacing.sm)
                            .frame(height: ToolbarGroup.itemHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.nookPlain)
                        .fixedSize()
                    }
                    // How full the context and the limits are; the docked panel shows them in its card instead.
                    if usage != .none {
                        ToolbarGroupDivider()
                        SessionUsageButton(source: usage)
                    }
                }
                .toolbarGroup()
            } else if model.directory.isEmpty, !docked, usage != .none {
                // No folder, so no branch: the ring alone opens the session's usage.
                SessionUsageButton(source: usage).toolbarGroup()
            }
        }
        .task(id: "\(model.directory)|\(docked)|\(agentWorking)") {
            if !docked { await model.follow(agentWorking: agentWorking) }
        }
        .onChange(of: model.working) { _, working in
            if !working { onChange?() }
        }
    }

    private func label(icon: String, text: String) -> some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            if model.working {
                ProgressView().controlSize(.mini)
            } else if model.error != nil {
                Image(icon: "exclamationmark.triangle.fill").font(NookTheme.font(10)).foregroundStyle(NookTheme.coral)
            } else {
                Image(icon: icon).font(NookTheme.font(10, .medium))
            }
            // The branch truncates when a wide side panel leaves the header little room, instead of the button
            // keeping its width and running on under the panel.
            Text(text).lineLimit(1).truncationMode(.middle).frame(minWidth: 0, maxWidth: 150, alignment: .leading)
            Image(icon: "chevron.down").font(NookTheme.font(7.5, .bold)).opacity(0.5)
        }
        .font(NookTheme.TextStyle.label)
        .foregroundStyle(NookTheme.textSecondary)
        .padding(.horizontal, 7)
        .frame(height: ToolbarGroup.itemHeight)
        .contentShape(Rectangle())
    }
}

extension EnvironmentValues {
    /// The session panel is docked beside the conversation, so the header's branch button is not needed.
    @Entry var sessionPanelDocked = false
    /// The checkouts of other projects a session Nook only sees changed files in (`SessionProjects`), for their sections
    /// in its session panel. A session Nook runs reads them from its run.
    @Entry var sessionOtherProjects: [String] = []
}

/// The session panel as a card beside the conversation, as tall as what it holds, for a window with room for it, until
/// you close it. It is the same panel the branch button opens as a popover when the window is narrower or it is closed.
struct DockedSessionPanel: View {
    private var workspace: WorkspaceManager { AppModel.shared.workspace }
    @StateObject private var model: FolderGitModel
    let runID: UUID?
    let agentWorking: Bool
    /// Whose context and limits the card under the panel shows.
    let usage: SessionUsageSource
    let showChanges: () -> Void

    init(directory: String, runID: UUID?, agentWorking: Bool, usage: SessionUsageSource, showChanges: @escaping () -> Void) {
        _model = StateObject(wrappedValue: FolderGitModel.make(directory: directory))
        self.runID = runID
        self.agentWorking = agentWorking
        self.usage = usage
        self.showChanges = showChanges
    }

    var body: some View {
        ScrollView {
            VStack(spacing: NookTheme.Spacing.md) {
                SessionPanel(model: model, runID: runID, agentWorking: agentWorking, showChanges: showChanges, close: {}, docked: true)
                    .cardBackground(NookTheme.field, stroke: NookTheme.border, radius: NookTheme.Radius.conversationCard)
                // The context and the limits, out of the composer: a card of its own under the panel.
                SessionUsageCard(source: usage, boxed: true)
            }
            // A page the agent opened rests under these cards.
            .sessionBrowserDockCards()
            // The scroll view would cut off the cards' outline.
            .padding(.vertical, NookTheme.Spacing.xxs)
            .padding(.trailing, NookTheme.Spacing.sm)
        }
        .scrollIndicators(.never)
        .sessionBrowserDockColumn()
        .task(id: "\(model.directory)|\(agentWorking)") { await model.follow(agentWorking: agentWorking) }
        .onChange(of: model.working) { _, working in
            if !working, let runID { workspace.refreshGit(runID) }
        }
    }
}

/// Beside a session still to start: only the chosen account's limits, in the same card and column as a running
/// session's, so you see how much room is left before you start.
struct DockedUsagePanel: View {
    let source: SessionUsageSource

    var body: some View {
        ScrollView {
            SessionUsageCard(source: source, boxed: true)
                // A page the agent opened rests under this card, its right edge on the card's.
                .sessionBrowserDockCards()
                // The scroll view would cut off the card's outline.
                .padding(.vertical, NookTheme.Spacing.xxs)
                .padding(.trailing, NookTheme.Spacing.sm)
        }
        .scrollIndicators(.never)
        .sessionBrowserDockColumn()
    }
}

/// The changes in a folder, laid out as a stacked diff (`StackedDiffList`): a toolbar with the number of files,
/// the lines and the buttons that fold every file or show the tree, then every file in one scroll, folded until you
/// open it.
struct FolderChangesSheet: View {
    @StateObject private var model: FolderGitModel
    @State private var expanded: Set<String> = []
    @State private var showsTree = false
    @State private var loaded = false

    init(directory: String) {
        _model = StateObject(wrappedValue: FolderGitModel.make(directory: directory))
    }

    var body: some View {
        let files = model.changes.map(StackedDiffFile.init)
        VStack(spacing: 0) {
            SidePanelToolbar {
                Text(tr("agents.turn.changedFiles", files.count))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: NookTheme.Spacing.sm)
                ToolbarIconButton("arrow.clockwise", tr("agents.pulls.refresh")) { Task { await model.refresh(urgent: true) } }
                StackedDiffToolbar(files: files, expanded: $expanded, showsTree: $showsTree)
            }
            if files.isEmpty {
                StackedDiffNote(text: loaded ? tr("agents.git.noChanges") : tr("ws.timeline.working"))
            } else {
                StackedDiffList(files: files, scope: model.directory, expanded: $expanded, showsTree: showsTree) { file, options in
                    guard let change = model.changes.first(where: { $0.path == file.path }) else { return "" }
                    return try await model.diff(change, options: options)
                }
            }
        }
        .task {
            await model.refresh()
            loaded = true
        }
    }
}
