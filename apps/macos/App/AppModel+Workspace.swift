import SwiftUI
import AppKit

extension RunProvider {
    var kind: AgentKind {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .gemini: return .gemini
        case .opencode: return .opencode
        case .cursor: return .cursor
        case .grok: return .grok
        case .antigravity: return .antigravity
        case .pi: return .pi
        case .acp: return .acp
        }
    }

    var color: Color { kind.color }

    init?(kind: AgentKind) {
        switch kind {
        case .claude: self = .claude
        case .codex: self = .codex
        case .gemini: self = .gemini
        case .opencode: self = .opencode
        case .cursor: self = .cursor
        case .grok: self = .grok
        case .antigravity: self = .antigravity
        case .pi: self = .pi
        case .acp: self = .acp
        }
    }
}

/// The main window's controller. A single window; opening brings it to front. It stays open until you close it, also
/// across a restart of Nook (an update, a new build): it opens again where it was.
@MainActor
final class WorkspaceWindowController {
    static let shared = WorkspaceWindowController()
    private var window: NSWindow?
    private var frameMemory: WindowFrameMemory?
    /// Whether the window's content is there. A closed window is kept to open again where it was, and its SwiftUI graph
    /// went on updating with every change to a session (the whole Agents tab, laid out at full size) while nothing showed.
    private let presence = WindowPresence()
    /// Quitting does not close the window: it is still open when Nook starts again.
    private var quitting = false

    private static let openKey = "window.open"

    var isKey: Bool { window?.isKeyWindow ?? false }
    /// Open, in front or not: also behind other apps or minimized in the Dock.
    var isOpen: Bool { window.map { $0.isVisible || $0.isMiniaturized } ?? false }

    /// Whether the window was open when Nook last quit.
    static var wasOpen: Bool { UserDefaults.standard.bool(forKey: openKey) }

    /// The screen the window is on while it has the keyboard: where a click in it came from.
    var keyScreen: NSScreen? { window?.isKeyWindow == true ? window?.screen : nil }

    /// `screen`: the window moves there first when it is on another one (the screen an update was started from).
    func show(app: AppModel, activate: Bool = true, on screen: NSScreen? = nil) {
        if window == nil {
            let root = WindowContent(presence: presence, background: NookTheme.canvas, minSize: CGSize(width: 900, height: 580)) {
                WorkspaceView()
            }
                .nookAttention()
                .environmentObject(app)
                .environmentObject(app.workspace)
                .environmentObject(app.workspace.settings)
            let host = WorkspaceHostingView(rootView: root)
            // The window sets its own minSize; letting the hosting view also drive it makes a pane's appearance resize
            // the window in a layout loop.
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.contentView = host
            // The appearance from Settings › Appearance for the window and everything presented from it (sheets inherit
            // the window's appearance). Asking for it with `.preferredColorScheme` inside the window and inside each sheet
            // makes the sheets re-negotiate it on every layout pass, which loops ("needing another Update Constraints in
            // Window pass").
            NookWindowLook.adopt(window)
            window.title = tr("ws.windowTitle")
            // The panel runs up under the traffic lights, as the open notch runs up under the camera; the title is in the
            // Dock and ⌘Tab.
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            // An empty unified toolbar makes the title bar a taller row with the traffic lights in its middle: the
            // sidebar's head (Nook, talk, split view) and a session's header share that row
            // (`PanelSidebarMetrics.titleBand`). Clicks in it still reach the content.
            window.toolbar = NSToolbar(identifier: "NookWorkspace")
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .none
            window.setContentSize(NSSize(width: 1240, height: 800))
            window.minSize = NSSize(width: 900, height: 580)
            window.isReleasedWhenClosed = false
            let frameMemory = WindowFrameMemory(window: window, name: "NookWorkspace")
            if !frameMemory.restore() {
                // First launch: about three quarters of the screen, never below the window's minimum.
                let visible = (screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1600, height: 1000)
                window.setContentSize(NSSize(width: max(window.minSize.width, (visible.width * 0.75).rounded()),
                                             height: max(window.minSize.height, (visible.height * 0.75).rounded())))
                window.center()
            }
            self.frameMemory = frameMemory
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.quitting else { return }
                    UserDefaults.standard.set(false, forKey: Self.openKey)
                    self.presence.shown = false
                }
            }
            presence.follow(window)
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.quitting = true }
            }
            self.window = window
        }
        if let window { DockPresence.shared.track(window) }
        presence.shown = true
        if let screen { move(to: screen) }
        UserDefaults.standard.set(true, forKey: Self.openKey)
        guard activate else {
            window?.orderFront(nil)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Centers the window on `screen`, keeping its size where it fits. Nothing when it is already there.
    private func move(to screen: NSScreen) {
        guard let window, window.screen != screen else { return }
        let visible = screen.visibleFrame
        let width = min(window.frame.width, visible.width)
        let height = min(window.frame.height, visible.height)
        window.setFrame(NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height), display: true)
    }
}

/// Whether a window that is kept after closing (to open again where it was) shows its content. Its SwiftUI graph would
/// otherwise go on updating with every change in the app while nothing shows.
@MainActor
final class WindowPresence: ObservableObject {
    @Published var shown = true
    /// The window is being resized by hand, or goes into or out of full screen: its content is laid out again on every
    /// frame of that, and nothing in it animates meanwhile (a side panel that folds as the window narrows, a list that
    /// stacks), so each frame lays it out once instead of running springs on top.
    @Published private(set) var resizing = false

    /// Minimized, the window shows nothing either: its content goes until it comes back out of the Dock. Closing is up to
    /// the window's owner.
    func follow(_ window: NSWindow) {
        let center = NotificationCenter.default
        for (name, resizing) in [(NSWindow.willStartLiveResizeNotification, true), (NSWindow.didEndLiveResizeNotification, false),
                                 (NSWindow.willEnterFullScreenNotification, true), (NSWindow.didEnterFullScreenNotification, false),
                                 (NSWindow.willExitFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false)] {
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.resizing != resizing else { return }
                    self.resizing = resizing
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shown = false }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shown = true }
        }
    }
}

/// The main window's content. Its headers run up into the title bar's row, where AppKit lets any view that does not
/// say otherwise move the window: a click on a button there (a side panel's cross, the sidebar's head) that moved the
/// pointer by a point dragged the window instead of pressing the button. Only `WindowTitleBarArea`, behind the empty
/// parts of that row, moves the window.
///
/// The buttons in that row (the panel toggles, a side panel's tabs and cross, the sidebar's head) work on the first
/// click, as a toolbar's do, also while the window is in the background: otherwise that click only brought the window
/// forward and the button seemed not to respond. Below the row a first click still only activates the window, unless
/// Nook is in front and only one of this window's own popovers holds the keyboard (`NSWindow.keyIsOwnPopover`): a row's
/// hover card is a popover, and the click that opens the row under it would otherwise only take key status back.
///
/// The view reports no safe area. With the title bar's safe area, a scroll view that starts inside that row grows up to
/// the window's top, whatever `.ignoresSafeArea` and `.clipped()` around it say, and lies over what sits above it: the
/// panel toggles over the docked session panel and a side panel's tabs and cross stopped taking clicks. The content is
/// measured from the window's top anyway (`PanelSidebarMetrics.titleBand`).
///
/// SwiftUI's own views inside this one (those of a scroll view, such as the one a side panel's tabs scroll in) still say
/// they can move the window, and they cannot be told otherwise: dragging a tab to put it elsewhere or to open it in a
/// window of its own dragged the whole window along. So while the pointer is over anything in that row but
/// `WindowTitleBarArea`, the window does not move at all (`TitleBandMoveGuard`).
final class WorkspaceHostingView<Content: View>: NSHostingView<Content> {
    private let moveGuard = TitleBandMoveGuard()

    required init(rootView: Content) {
        super.init(rootView: rootView)
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        moveGuard.attach(to: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        moveGuard.track()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return super.acceptsFirstMouse(for: event) }
        let point = convert(event.locationInWindow, from: nil)
        let fromTop = isFlipped ? point.y : bounds.height - point.y
        return fromTop <= PanelSidebarMetrics.titleBand || window?.keyIsOwnPopover == true
            || super.acceptsFirstMouse(for: event)
    }
}

/// Keeps a window still while the pointer is over the title bar's row anywhere but the empty title bar
/// (`WindowTitleBarArea`): a tab, a button or a header there is dragged, pressed or let go of, and the window stays put.
///
/// It has to be still before the mouse-down: the window server starts moving a window by its title bar on the
/// mouse-down itself, before the app hears of it, so making it unmovable on the mouse-down (as this did at first) came
/// too late and a dragged tab still took the whole window along. The pointer is followed with a tracking area over the
/// row; the mouse-down is still looked at too, for a click without a move before it. The window can be moved again as
/// soon as the pointer is over the empty title bar or out of the row with the button up, also when a drag ate the
/// mouse-up (the button is watched, as `SidePanelTearOff` does).
@MainActor
final class TitleBandMoveGuard: NSResponder {
    private var monitor: Any?
    private var timer: Timer?
    private weak var window: NSWindow?
    private weak var host: NSView?
    private var area: NSTrackingArea?
    /// The window this made unmovable (and not its owner).
    private weak var held: NSWindow?

    /// Whether the pointer `fromTop` points below the window's top, on `hit`, should keep the window still.
    nonisolated static func holdsStill(fromTop: CGFloat, hit: NSView?) -> Bool {
        fromTop <= PanelSidebarMetrics.titleBand && !(hit is WindowTitleBarArea.TitleBarView)
    }

    func attach(to host: NSView) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        release()
        self.host = host
        window = host.window
        track()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated { self?.follow(event) }
            return event
        }
    }

    /// Lays the tracking area over the row again; the host calls it from `updateTrackingAreas`.
    func track() {
        if let area { host?.removeTrackingArea(area) }
        area = nil
        guard let host, host.window != nil else { return }
        let band = min(PanelSidebarMetrics.titleBand, host.bounds.height)
        let rect = NSRect(x: 0, y: host.isFlipped ? 0 : host.bounds.height - band, width: host.bounds.width, height: band)
        let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self)
        host.addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { follow(event) }
    override func mouseMoved(with event: NSEvent) { follow(event) }
    override func mouseExited(with event: NSEvent) { letGo() }

    private func follow(_ event: NSEvent) {
        guard let window, event.window === window, let frame = window.contentView?.superview else { return }
        let point = frame.convert(event.locationInWindow, from: nil)
        let fromTop = frame.isFlipped ? point.y : frame.bounds.height - point.y
        if Self.holdsStill(fromTop: fromTop, hit: window.contentView?.hitTest(point)) {
            hold(window)
        } else {
            letGo()
        }
    }

    private func hold(_ window: NSWindow) {
        timer?.invalidate()
        timer = nil
        guard held == nil, window.isMovable else { return }
        window.isMovable = false
        held = window
    }

    /// Lets the window move again, once the button is up: a drag that is still going on keeps it still until then.
    private func letGo() {
        guard held != nil else { return }
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return release() }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
                self?.release()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func release() {
        timer?.invalidate()
        timer = nil
        held?.isMovable = true
        held = nil
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
    }
}

/// A kept window's root: `content` while the window is open, its background alone while it is closed or minimized.
/// Where you were lives outside the content (the view model, `settingsSection`), so the window opens again on it.
struct WindowContent<Content: View>: View {
    @ObservedObject var presence: WindowPresence
    let background: Color
    let minSize: CGSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        if presence.shown {
            content()
                .transaction { [resizing = presence.resizing] transaction in
                    if resizing { transaction.disablesAnimations = true }
                }
        } else {
            background.frame(minWidth: minSize.width, minHeight: minSize.height)
        }
    }
}

extension AppModel {
    // MARK: - Workspace

    /// Connects the workspace to the rest of Nook. Run once at startup.
    func startWorkspace() {
        workspace.executable = { [weak self] provider in
            // Antigravity sessions run on Google's ACP server that Nook installs, not on the Antigravity app.
            if provider == .antigravity { return AntigravityInstaller.shared.installed?.executable }
            return self?.history.executables[provider.kind]
        }
        workspace.accountEnvironment = { [weak self] profileID in
            guard let self, let profile = self.profiles.profile(id: profileID) else { return [:] }
            return self.profiles.launchEnvironment(profile)
        }
        workspace.accountExecutable = { [weak self] profileID in self?.profiles.profile(id: profileID)?.executableOverride }
        // The composers' sentence suggestions on your subscription: the agent's CLI, in an empty folder, briefly.
        ComposerCompleter.shared.agentWriter = { [weak self] prompt, schema in
            await self?.workspace.generateText(prompt, schema: schema, task: nil, prefer: nil, profileID: nil,
                                               cwd: FileManager.default.temporaryDirectory.path, timeout: 25)
        }
        workspace.accountArguments = { [weak self] profileID in self?.profiles.profile(id: profileID)?.launchArguments ?? [] }
        workspace.accountModels = { [weak self] profileID in self?.profiles.profile(id: profileID)?.customModels ?? [] }
        workspace.accountHome = { [weak self] profileID in self?.profiles.profile(id: profileID)?.homeURL.path ?? profileID }
        workspace.accountName = { [weak self] profileID in
            guard let self, let profile = self.profiles.profile(id: profileID) else { return nil }
            return AccountLabel.name(profile, app: self)
        }
        // "Auto" picks among every connected agent and account that Settings › Workspace › Auto model choice allows.
        workspace.autoAccounts = { [weak self] in
            guard let self else { return [] }
            return self.connectedProviders.flatMap { provider in
                self.connectedProfiles(for: provider)
                    .filter { self.workspace.settings.autoAllows(provider, profileID: $0.id) }
                    .map { AutoModel.Account(provider: provider, profileID: $0.id) }
            }
        }
        // "Auto" picks a lighter model as an account's 5-hour or weekly window runs full.
        workspace.usageWindows = { [weak self] profileID in
            guard let self, let profile = self.profiles.profile(id: profileID) else { return [] }
            let now = Date()
            return self.quota.limits(for: profile).map { AutoModel.Window(percent: $0.percent, elapsed: $0.elapsed(at: now)) }
        }
        workspace.onApproval = { [weak self] run, pending in self?.presentWorkspaceApproval(run, pending) }
        workspace.onApprovalGone = { [weak self] requestID in
            SystemNotifier.shared.withdraw("wsapproval-" + requestID)
            self?.viewModel.dismissCard(id: "wsapproval-" + requestID)
        }
        workspace.onTurnFinished = { [weak self] run in self?.workspaceTurnFinished(run) }
        workspace.onAudit = { [weak self] tool, args, result in self?.store.audit(tool: tool, args: args, result: result) }
        NookEventCenter.shared.audit = { [weak self] tool, args, result in self?.store.audit(tool: tool, args: args, result: result) }
        startAgentUpdates()
        workspace.onQuestion = { [weak self] run, pending in
            CompanionNotifier.shared.question(run, pending)
            NookEventCenter.shared.post(.sessionNeedsAttention, run: run, detail: "Asks the user a question")
            self?.workspaceQuestion(run)
        }
        // Claude Code reports a change in its limits while it works: read them again.
        workspace.onRateLimits = { [weak self] in self?.refreshQuotas() }
        // Codex reports its new limits while it works: they show right away, without asking its app-server.
        workspace.onCodexRateLimits = { [weak self] limits, profileID in
            // An account removed meanwhile has no limits to show; without this guard its push would land on the default one.
            guard let self, let params = limits.object as? [String: Any], let profile = self.profiles.profile(id: profileID) else { return }
            // The default account (no home of its own) is `~/.codex`, as `QuotaService` reads it.
            self.codex.apply(pushed: params, home: profile.home.map { _ in profile.homeURL })
        }
        // A turn ran into a limit: the limits shown are read again now (at most once a minute), so they say so.
        workspace.onLimitReached = { [weak self] in self?.refreshQuotas(maxAge: 60) }
        // Before a switch goes on at another account on its own: does that account's login still work?
        workspace.signInCheck = { [weak self] provider, profileID in
            guard let self, let arguments = AccountSignInCheck.statusArguments(provider),
                  let executable = self.history.executables[provider.kind] else { return nil }
            let profile = self.profiles.profile(id: profileID) ?? .defaultProfile(provider.kind)
            let environment = AgentCommand.environment(base: ProcessInfo.processInfo.environment, executable: executable,
                                                       extra: profile.environment)
            return await Task.detached(priority: .userInitiated) {
                guard let output = try? ProcessRunner.run(executable, arguments, in: NookPaths.brainScratchDirectory.path,
                                                          environment: environment, timeout: 15),
                      !output.timedOut else { return nil }
                return AccountSignInCheck.needsSignIn(provider, output: output.stdout)
            }.value
        }
        // A turn stopped on a limit without saying when it resets: the account's own full windows say it.
        workspace.limitResetHint = { [weak self] run in
            guard let self, let profile = self.profiles.profile(id: run.profileID) else { return nil }
            return UsageLimits.fullWindowsReset(self.quota.limits(for: profile).map { ($0.percent, $0.resetsAt) })
        }
        // Claude Code reports how full its subscription windows are while it works: show them right away.
        workspace.onPlanWindow = { [weak self] reading, profileID in
            guard let self, let profile = self.profiles.profile(id: profileID), profile.kind == .claude else { return }
            self.hub.applyPlanReading(reading, home: profile.home.map(AgentProfile.normalize) ?? "")
        }
        // Signed in to Antigravity (when linking it, or in a session): its limits show right away.
        workspace.onAntigravitySignedIn = { [weak self] in
            self?.antigravityUsage.refreshNow(force: true)
            self?.history.refresh(minimumInterval: 0)
        }
        workspace.openBuiltInTerminal = { [weak self] folder in self?.openTerminal(in: folder) }
        // The git button finds and opens pull requests through the GitHub connector, when it is set up.
        // GitHub, or a GitLab merge request (with its token from Settings).
        ForgeEnvironment.install()
        workspace.pullRequestSnapshot = { url in
            if GitHubPullRequests.parse(url) != nil { return await GitHubPullRequests.snapshot(url: url) }
            if url.absoluteString.contains("/-/merge_requests/") { return await GitLabMergeRequests.snapshot(url: url) }
            return await PullRequestForges.snapshot(url: url)
        }
        // GitHub says when a watched pull request changed, so the watch reads it at once instead of at the next sweep.
        workspace.pullRequestEvents = { GitHubPullRequestEventStream.changes($0) }
        // The tray above the composer reads its pull request with the same accounts, into the one shared status.
        PullRequestStatusStore.shared.fetch = workspace.pullRequestSnapshot
        PullRequestStatusStore.shared.onAliasRecorded = { [weak workspace] in
            workspace?.deduplicatePullRequestWatches()
            PullRequestSync.shared.deduplicateStored()
        }
        PullRequestSync.shared.seedStatuses(watches: workspace.runs.flatMap(\.prWatches))
        workspace.deduplicatePullRequestWatches()
        PullRequestSync.shared.deduplicateStored()
        workspace.pullRequestLookup = { repo, branch in
            guard let found = await SourceForge.requests(repo: repo, branch: branch) else { return (nil, false) }
            let open = found.first { $0.state.isOpen }.flatMap { URL(string: $0.url) }
            return (open, open == nil && found.contains { !$0.state.isOpen })
        }
        workspace.pullRequestCreate = { repo, title, body, head, base in
            await GitHubCLILogin.read()
            guard SourceForge.canCreate(repo) else { return nil }
            return try await SourceForge.create(repo: repo, title: title, body: body, head: head, base: base, draft: false)
        }
        workspace.pullRequestCreated = { [weak self] run, url in self?.showCreatedPullRequest(url, run: run) }
        PullRequestSync.shared.found = { [weak self] run, url in self?.showCreatedPullRequest(url, run: run) }
        // Auto-settle and the branch pull request sync run with or without a list on screen, from just after launch.
        SessionTidier.shared.start(app: self)
        // Project scripts run in a terminal that belongs to the session's folder, without taking you away from where you are.
        workspace.runScript = { folder, command, title in
            let terminal = TerminalStore.shared.open(in: folder, command: command, title: title)
            return { [weak terminal] in terminal?.running ?? false }
        }
        // Workflows: their sessions run on the account the folder's composer would pick, every start, answer and command
        // goes to the activity log, and the runs that were active before a restart go on.
        let workflows = AgentWorkflowRunner.shared
        workflows.profileFor = { [weak self] provider, folder in
            guard let self else { return provider.rawValue }
            let connected = self.connectedProfiles(for: provider).map(\.id)
            return self.workspace.settings.composerDefaults(for: folder).profile(for: provider, connected: connected)
                ?? self.profiles.preferredProfile(provider.kind).id
        }
        workflows.onAudit = { [weak self] tool, args, result in self?.store.audit(tool: tool, args: args, result: result) }
        workflows.attach(workspace)
        // Your answer to nook.json commands that waited for you goes to the activity log, with the exact commands.
        ProjectScriptApprovals.shared.onDecision = { [weak self] request, decision in
            let commands = request.scripts.map(\.command).joined(separator: " ; ")
            self?.store.audit(tool: "project_scripts_" + request.purpose.rawValue,
                              args: "\(request.folder) · \(commands)", result: String(describing: decision))
        }
        workspace.openTerminalFolders = { TerminalStore.shared.sessions.map(\.directory) }
        workspace.onLowDiskSpace = { [weak self] free, freed, worktrees in self?.warnLowDiskSpace(free: free, freed: freed, worktrees: worktrees) }
        BrowserProfiles.project = { [weak self] key in
            guard let self else { return nil }
            let settings = self.workspace.settings
            let run: WorkspaceRun?
            let path: String
            switch key {
            case .run(let id):
                run = self.workspace.run(id)
                path = run?.projectPath ?? ""
            case .folder(let folder):
                run = self.workspace.runs.first { WorkspacePathPolicy.normalize($0.workingDirectory) == folder }
                path = run?.projectPath ?? folder
            }
            // A path on another machine is not this Mac's project, whatever its name; the owner of the setting is the identity.
            guard run?.isRemote != true, !path.isEmpty else { return nil }
            return settings.projectOverrides.project(containing: path) ?? path
        }
        BrowserProfiles.policy = { [weak self] project in
            guard let settings = self?.workspace.settings else { return .forget }
            return project.map { settings.sessionDefaults(for: $0).browserSignIns } ?? settings.browserSignInPolicy
        }
        // The answer goes where the question came from: a project that asks of its own keeps it, the rest is for all.
        BrowserProfiles.answer = { [weak self] key, keep in
            guard let settings = self?.workspace.settings else { return }
            let policy: BrowserSignInPolicy = keep ? .keep : .forget
            if let key, let project = BrowserProfiles.project(key), settings.isOverridden(.browserSignIns, for: project) {
                settings.setOverride(.browserSignIns, policy.stored, for: project)
            } else {
                settings.browserSignInPolicy = policy
            }
            if !keep { BrowserProfiles.sweep() }
        }
        BrowserProfiles.sweep()
        startWorkspaceBridge()
        // Sessions a restart cut off go on, once the agents' executables are known (history loads in the background).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self?.workspace.continueInterruptedRuns()
        }
    }

    /// Nook's terminal, browser and pull requests for the agents (see WorkspaceBridge): requests that need you appear as
    /// the same approval card as any other agent request, and sessions Nook starts get the bridge on their command line.
    private func startWorkspaceBridge() {
        let bridge = WorkspaceBridge.shared
        bridge.app = self
        bridge.onApproval = { [weak self] request in self?.presentBridgeApproval(request) }
        bridge.onApprovalGone = { [weak self] id in
            SystemNotifier.shared.withdraw("bridge-" + id)
            self?.viewModel.dismissCard(id: "bridge-" + id)
        }
        // Another chat picked for a waiting message: the notch card says the new one, and a macOS banner that still names
        // the old chat goes (the request itself stays in Nook).
        bridge.onApprovalChanged = { [weak self] request in
            let approval = ApprovalCenter.make(request)
            SystemNotifier.shared.withdraw(approval.cardToken)
            guard let self, var card = self.viewModel.card(id: approval.cardToken), let action = approval.action else { return }
            card.detail = .action(action, note: approval.note)
            self.viewModel.updateCard(card)
        }
        bridge.start()
        RemoteMCPServer.shared.bridge = bridge
        RemoteMCPServer.shared.set(wanted: WorkspaceSettings.shared.remoteMCPEnabled)
        workspace.bridgeLaunch = { WorkspaceBridge.shared.launch }
    }

    private func presentBridgeApproval(_ request: BridgeRequest) {
        CompanionNotifier.shared.approval(ApprovalCenter.make(request))
        var open: (label: String, action: () -> Void)?
        switch request.caller.kind {
        case .run(let runID):
            // Already looking at this session: the request is shown there, no card on top of it.
            if viewModel.isShowing(.agents), viewModel.selectedAgentID == "run:" + runID.uuidString,
               viewModel.sessionTool == .conversation { return }
            open = (label: tr("ws.approval.open"), action: { [weak self] in self?.openWorkspace(run: runID) })
        case .external:
            open = nil
        }
        let folder = (request.caller.directory as NSString).lastPathComponent
        let context = request.caller.title.isEmpty ? "\(request.caller.agent) · \(folder)"
            : "\(request.caller.agent) · \(AgentFormat.title(request.caller.title))"
        presentApprovalCard(ApprovalCenter.make(request), context: context, open: open)
    }

    /// Opens your agents in the notch (or in the main window while that is open, which comes forward), optionally on one
    /// session or straight into a new one.
    func openWorkspace(run id: UUID? = nil, newSession: Bool = false) {
        if let id {
            workspace.selectedRunID = id
            viewModel.selectedAgentID = "run:" + id.uuidString
        }
        // A new session starts in the Agents tab itself: the + next to Sessions.
        if newSession { viewModel.selectedAgentID = "new" }
        viewModel.sheet = nil
        viewModel.windowSheet = nil
        viewModel.show(.panel(.agents))
    }

    /// The main window: the notch's tabs with more room, opened only on request. `continuing`: the tab you were on in the
    /// notch, which the window opens on. `activate`: false when Nook starts with the window it had open when it quit, which
    /// comes back without taking the keyboard from the app you are in. `screen`: the screen it opens on, when not the one
    /// it was last on.
    func openWindow(continuing tab: PanelTab? = nil, activate: Bool = true, on screen: NSScreen? = nil) {
        if case .panel = viewModel.state { viewModel.show(.idle) }
        if let tab {
            viewModel.windowSheet = nil
            viewModel.windowTab = tab == .nook ? .chat : tab
        } else if !WorkspaceWindowController.shared.isOpen {
            // Already open, it stays where you are.
            viewModel.prepareWindow()
        }
        WorkspaceWindowController.shared.show(app: self, activate: activate, on: screen)
    }

    /// Profile associated with a workspace run.
    func profile(for run: WorkspaceRun) -> AgentProfile? {
        profiles.profile(id: run.profileID)
    }

    private func presentWorkspaceApproval(_ run: WorkspaceRun, _ pending: PendingPermission) {
        CompanionNotifier.shared.approval(run, pending)
        NookEventCenter.shared.post(.sessionNeedsAttention, run: run, detail: "Waits for the user's approval")
        // Looking at the conversation (in the notch or the main window): the request is right there. With the terminal or
        // browser open it is not, so a card.
        if viewModel.isShowing(.agents), viewModel.selectedAgentID == "run:" + run.id.uuidString,
           viewModel.sessionTool == .conversation { return }
        let runID = run.id
        presentApprovalCard(ApprovalCenter.make(pending, run: run), context: "\(run.provider.displayName) · \(run.title)",
                            open: (label: tr("ws.approval.open"), action: { [weak self] in self?.openWorkspace(run: runID) }))
    }

    /// The agent asks a question in a session you are not looking at: a short notice that opens it.
    private func workspaceQuestion(_ run: WorkspaceRun) {
        if viewModel.isShowing(.agents), viewModel.selectedAgentID == "run:" + run.id.uuidString,
           viewModel.sessionTool == .conversation { return }
        let runID = run.id
        let message = tr("ws.notice.question", run.provider.displayName, run.title)
        logNotice(.waiting, title: message, target: .run(runID), key: "wsquestion-" + runID.uuidString,
                  source: .agents, app: run.provider.rawValue, urgent: true)
        // The question is in the conversation, which a click opens: the card is the same line as the strip.
        let show: () -> Void = { [weak self] in
            self?.viewModel.notify(message, button: tr("ws.notice.open")) { [weak self] in self?.openWorkspace(run: runID) }
        }
        deliverNotice(.agents, app: run.provider.rawValue, id: "wsquestion-" + runID.uuidString, urgent: true, title: message,
                      sound: .attention, kind: .warning, card: show, strip: show, open: { [weak self] in self?.openWorkspace(run: runID) },
                      banner: NoticeBanner(target: .run(runID)))
    }

    private func workspaceTurnFinished(_ run: WorkspaceRun) {
        // A turn the agent woke up for by itself (a background command or subagent ended) gives no "done" notice, here
        // or on the phone (`AgentWake`); its other bookkeeping below still runs.
        let woke = TimelinePresentation.lastTurn(workspace.timeline(run.id)).first.map(TimelinePresentation.isWake) ?? false
        let announces = AgentWake.announces(run.status == .failed ? .failed : .done, byYou: !woke)
        if announces {
            CompanionNotifier.shared.turnFinished(run)
            // Outside agents and webhooks hear it too (`NookEvents`): what happened, not what the agent said.
            NookEventCenter.shared.post(run.status == .failed ? .sessionFailed : .sessionFinished, run: run,
                                        detail: run.status == .failed ? (run.limitedAt != nil ? "Usage limit reached" : "The turn failed") : nil)
        }
        recap.turnEnded(session: "run-" + run.id.uuidString)
        // An agent may have pushed or opened a pull request: the list reads it again shortly (see `followTurn`).
        PullRequestStore.shared.followTurn()
        // The turn used part of the plan: show the limits as they are now.
        switch run.provider {
        case .claude: claudeUsage.refreshNow()
        case .codex: codex.refreshNow()
        case .antigravity: antigravityUsage.refreshNow()
        // These agents report no subscription limits (see QuotaService).
        case .gemini, .opencode, .cursor, .grok, .pi, .acp: break
        }
        guard announces else { return }
        let state: AgentAttention = run.status == .failed ? (run.limitedAt != nil ? .limited : .failed) : .ready
        guard attentionLedger.shouldNotify(id: run.id.uuidString, state: state, turn: Int(run.updatedAt.timeIntervalSince1970)) else { return }
        // Only notify if the user is not already looking at the workspace window.
        guard !WorkspaceWindowController.shared.isKey else { return }
        let failed = run.status == .failed
        let runID = run.id
        // A session Nook runs says what it replied last in its timeline; the lines it changed are not counted per turn.
        let reply = workspace.timeline(runID).last { $0.kind == .assistant }?.text ?? ""
        // A usage limit: when it goes on (by itself or not) and that you can go on now with another model, instead of the
        // agent's own error text, so it never goes on by itself without you knowing you could choose.
        let limitStep = workspace.limitNextStep(workspace.run(runID) ?? run)
        let notice = AgentStatusNotice(agent: run.provider.displayName, project: (run.projectPath as NSString).lastPathComponent,
                                 topic: run.title,
                                 summary: failed ? (limitStep ?? run.statusDetail ?? "") : AgentHub.oneLine(reply),
                                 state: failed ? .failed : .done,
                                 session: "run:" + runID.uuidString)
        deliverAgentNotice(notice, app: run.provider.rawValue, target: .run(runID),
                           open: { [weak self] in self?.openWorkspace(run: runID) },
                           reply: { [weak self] text in
                               let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
                               guard !message.isEmpty else { return }
                               self?.workspace.submit(runID, text: message, fromYou: true)
                           })
    }

    // MARK: - Accounts

    /// Reauthenticates this account: in your browser where the agent's login allows it (then Nook comes back and runs
    /// `then`), else in its own Terminal window. Other accounts and active sessions remain unaffected.
    func reauthenticate(_ profile: AgentProfile, then: (() -> Void)? = nil) {
        if signInInBrowser(profile, then: then) { return }
        let command: String
        switch profile.kind {
        case .claude: command = profile.environmentPrefixOnly + "claude /login"
        case .codex: command = profile.environmentPrefixOnly + "codex login"
        case .gemini: command = "gemini"
        // Antigravity signs in again through Nook, in your browser.
        case .antigravity:
            if agentConnect[profile.id]?.isBusy != true { connectAntigravity(profile, fresh: true) }
            return
        case .opencode, .cursor, .grok, .pi: command = profile.kind.loginCommand
        // ACP agents sign in themselves, in their first session.
        case .acp: return
        }
        let intro = "echo " + TerminalLauncher.shellQuote(tr("accounts.reauthIntro", profile.kind.name))
        do {
            try runVisibly(intro + " && " + command, in: FileManager.default.homeDirectoryForCurrentUser.path,
                           name: "nook-login-\(profile.id)", title: tr("accounts.terminalTitle.login", profile.kind.name))
        } catch {
            ToastCenter.shared.error(tr("accounts.terminalFailed", error.localizedDescription))
            return
        }
        // Only the login files are read while waiting (`refreshAccounts`); once the account shows the new login, one full
        // refresh and a read of its limits follow, and the asking stops.
        let before = history.profileAccounts[profile.id]
        Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                await self.history.refreshAccounts()
                if self.history.profileAccounts[profile.id] != before {
                    self.history.refresh(minimumInterval: 0)
                    self.refreshQuotas()
                    self.workspace.noteSignedIn(profile.id)
                    return
                }
            }
        }
    }

    /// Signs out: only for this account. Codex has a dedicated command; Claude Code uses /logout.
    func logout(_ profile: AgentProfile) {
        if profile.kind == .claude, profile.usesAPIKey {
            profiles.setAPIKey("", for: profile)
            history.refresh(minimumInterval: 0)
            return
        }
        let command: String
        switch profile.kind {
        case .claude: command = profile.environmentPrefixOnly + "claude /logout"
        case .codex: command = profile.environmentPrefixOnly + "codex logout"
        case .gemini, .antigravity, .opencode, .cursor, .grok, .pi, .acp: return
        }
        do {
            try runVisibly(command, in: FileManager.default.homeDirectoryForCurrentUser.path,
                           name: "nook-logout-\(profile.id)", title: tr("accounts.terminalTitle.logout", profile.kind.name))
        } catch {
            ToastCenter.shared.error(tr("accounts.terminalFailed", error.localizedDescription))
            return
        }
        let before = history.profileAccounts[profile.id]
        Task { [weak self] in
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                await self.history.refreshAccounts()
                // Signed out: one full refresh, and no more asking.
                if self.history.profileAccounts[profile.id] != before {
                    self.history.refresh(minimumInterval: 0)
                    return
                }
            }
        }
    }

    /// Configures how an account authenticates. A Claude key is saved in the Keychain; a Codex key is passed via stdin to
    /// `codex login --with-api-key`, saving it to that account's directory. The key never appears in arguments or logs.
    func setAPIKey(_ key: String, for profile: AgentProfile) async throws {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        switch profile.kind {
        case .claude:
            profiles.setAuth(profile.id, clean.isEmpty ? .cli : .apiKey)
            profiles.setAPIKey(clean, for: profile)
        case .codex:
            guard !clean.isEmpty else { return }
            guard let executable = history.executables[.codex] else { throw NookError(tr("ws.error.noExecutable", "Codex")) }
            var prepared = AgentCommand.environment(base: ProcessInfo.processInfo.environment, executable: executable,
                                                    extra: profile.environment)
            prepared["NOOK_INTERNAL"] = "1"
            let environment = prepared
            try await Task.detached(priority: .userInitiated) {
                try Self.pipeKey(clean, to: executable, arguments: ["login", "--with-api-key"], environment: environment)
            }.value
            profiles.setAuth(profile.id, .apiKey)
        case .gemini, .antigravity, .opencode, .cursor, .grok, .pi, .acp:
            return
        }
        history.refresh(minimumInterval: 0)
        refreshQuotas()
    }

    /// Adds an account authenticating via API key. If saving the key fails, the account is removed.
    func addAccount(_ kind: AgentKind, label: String, apiKey: String) async throws {
        let profile = profiles.add(kind: kind, label: label)
        do {
            try await setAPIKey(apiKey, for: profile)
        } catch {
            profiles.remove(profile.id)
            throw error
        }
        connect(profiles.profile(id: profile.id) ?? profile)
    }

    /// Reverts to CLI login via the agent itself. Any Claude key is removed from the Keychain.
    func useCLILogin(_ profile: AgentProfile) {
        if profile.kind == .claude { profiles.setAPIKey("", for: profile) }
        profiles.setAuth(profile.id, .cli)
        history.refresh(minimumInterval: 0)
    }

    private nonisolated static func pipeKey(_ key: String, to executable: String, arguments: [String], environment: [String: String]) throws {
        // The key goes in over stdin from a background queue, with a deadline: a login command that hangs or exits
        // without reading it can neither block nor crash Nook.
        let result = try ProcessRunner.run(executable, arguments, environment: environment,
                                           stdin: Data((key + "\n").utf8), timeout: 60)
        guard result.status == 0, !result.timedOut else {
            // The output cannot contain the key (passed via stdin), but only the last line is displayed.
            let text = result.stdout + "\n" + result.stderr
            let last = text.split(separator: "\n").last.map(String.init) ?? ""
            throw NookError(tr("accounts.codexKeyFailed") + (last.isEmpty ? "" : " " + String(last.prefix(200))))
        }
    }
}

extension AgentProfile {
    /// Only the account directory prefix (no key), used for login and logout commands.
    var environmentPrefixOnly: String {
        guard let home, let variable = kind.homeVariable else { return "" }
        return "\(variable)=\(AgentProfile.shellPath(kind.homeValue(home))) "
    }
}

extension AppModel {
    /// A terminal in Nook, in `folder`, optionally running `command` first. In the notch it opens with the agent session
    /// working in that folder, or under Agents › Terminals when no session is; in the main window while that is open.
    func openTerminal(in folder: String, command: String? = nil, title: String? = nil) {
        TerminalStore.shared.open(in: folder, command: command, title: title)
        if let session = sessionID(workingIn: folder) {
            viewModel.selectedAgentID = session
            viewModel.sessionTool = .terminal
        } else {
            viewModel.selectedAgentID = AgentsPage.terminals
        }
        viewModel.show(.panel(.agents))
    }

    /// A terminal next to the chat, in `folder`, running `command`: what the chat runs (`run_command`) stays in sight
    /// beside the answer, in the same terminal side panel a session has, instead of moving you to Agents.
    func openTerminalBesideChat(in folder: String, command: String, title: String) {
        TerminalStore.shared.open(in: folder, command: command, title: title)
        // One thing beside the chat at a time: the terminal takes the browser's place, and covers an open app until it closes.
        viewModel.browserBesideChat = false
        viewModel.terminalBesideChat = folder
        showChat(focus: false)
    }

    /// The Agents tab on one of the tools that belong to no single session.
    func showWorkbench(_ tool: WorkbenchTool) {
        switch tool {
        case .terminals: viewModel.selectedAgentID = AgentsPage.terminals
        case .browser: viewModel.selectedAgentID = AgentsPage.browser
        case .worktrees: viewModel.selectedAgentID = AgentsPage.worktrees
        }
        viewModel.show(.panel(.agents))
    }

    /// The session in the Agents list whose folder (or worktree) is `folder`: one Nook runs first, then one it sees.
    private func sessionID(workingIn folder: String) -> String? {
        let target = URL(fileURLWithPath: folder).standardizedFileURL.path
        func same(_ path: String) -> Bool { !path.isEmpty && URL(fileURLWithPath: path).standardizedFileURL.path == target }
        if let run = workspace.activeRuns.first(where: { !$0.archived && same($0.workingDirectory) })
            ?? workspace.runs.first(where: { !$0.archived && same($0.workingDirectory) }) {
            return "run:" + run.id.uuidString
        }
        return agentSessions.first { same($0.cwd) }?.id
    }

    /// Runs a command for the user where they can see it: the built-in terminal, or the terminal app they chose.
    func runVisibly(_ command: String, in folder: String, name: String, title: String) throws {
        if workspace.settings.terminalBundleID == WorkspaceSettings.builtInTerminal {
            openTerminal(in: folder, command: command, title: title)
        } else {
            try TerminalLauncher.run(command: command, in: folder, name: name)
        }
    }
}

extension AppModel {
    /// The startup disk runs low (`WorkspaceManager.watchDiskSpace`, after it freed what it could): how much is free and
    /// what the agents' worktrees take, with the way to Settings › Worktrees. A macOS notification that reaches you
    /// wherever you are; without permission for one, a warning in Nook.
    func warnLowDiskSpace(free: Int64, freed: Int64, worktrees: Int64?) {
        var body = worktrees.map { tr("disk.low.body", DiskUsage.format(free), DiskUsage.format($0)) }
            ?? tr("disk.low.bodyNoSize", DiskUsage.format(free))
        if freed > 0 { body += " " + tr("disk.low.freed", DiskUsage.format(freed)) }
        let open: () -> Void = { [weak self] in self?.openSettings(section: .worktrees) }
        SystemNotifier.shared.notice(id: "disk-low", title: tr("disk.low.title"), body: body,
                                     banner: NoticeBanner(level: .timeSensitive), open: open) {
            ToastCenter.shared.warning(tr("disk.low.title"), detail: body,
                                       action: NookToastAction(title: tr("disk.low.open"), perform: open))
        }
    }
}
