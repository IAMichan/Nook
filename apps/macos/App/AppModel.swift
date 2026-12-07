import SwiftUI
import Combine
import AppKit
import Carbon.HIToolbox
import PDFKit
import UniformTypeIdentifiers
import NaturalLanguage

/// Orchestrates services, brain, and the panel every surface shows. The UI interacts solely with this object.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    /// The panel the main window, the notch and sheets all show. Owned here, not by the notch: the notch is optional.
    let viewModel: PanelViewModel
    /// The notch's window, showing `viewModel` while the notch is on.
    let notch: NotchController
    let settings = AppSettings.shared
    let store = NookStore()
    let calendar = CalendarService()
    let nowPlaying = NowPlayingService()
    let hub = AgentHub()
    /// The merged session lists, kept until one of the lists they come from changes (see `AppModel+Sessions`).
    var sessionListsCache: SessionListsCache?
    /// `agentSessions` and the lists it was made from (see there).
    var agentSessionsCache: (runs: [WorkspaceRun], sessions: [AgentSession], detected: [AgentSession], value: [AgentSession])?
    /// The Agents list's rows, kept until what they are made from changes (`AppModel+AgentList`).
    var agentListMemo: AgentListMemo?
    /// Counts up whenever an object the list's rows read without a key of their own changes (history, accounts,
    /// settled marks, project names), so `agentListMemo` is made again after it.
    var agentListGeneration = 0
    /// For each session Nook runs, when its transcript was last written outside Nook as last followed (see
    /// `followTerminalContinuations`): each change is read once.
    var followedTranscripts: [UUID: Date] = [:]
    let voice = VoiceService()
    let screen = ScreenReader()
    let recap = RecapStore()
    let speech = SpeechOutput()
    let wake = WakeWordService()
    /// Real-time on-screen content across all displays, indexed locally.
    let screenContext = ScreenContext()
    /// Calendar, mail, browser, GitHub, Stripe, etc.: context sources for Nook.
    let connectors = ConnectorHub()
    let codex = CodexUsage()
    /// Antigravity's quota windows, read from Google.
    let antigravityUsage = AntigravityUsage()
    /// The CLIProxyAPI hubs added in Settings, and what each reports about its accounts.
    let cliProxy = CLIProxyUsage()
    /// Claude's subscription limits, asked of the `claude` CLI for every signed-in Claude account.
    private(set) lazy var claudeUsage = ClaudeUsage(
        hub: hub,
        profiles: { [weak self] in
            guard let self else { return [] }
            return self.profiles.profiles(for: .claude).filter { self.history.profileAccounts[$0.id] != nil }
        },
        executable: { [weak self] in self?.history.executables[.claude] }
    )

    /// Reads the limits of all linked accounts right away (Claude, Codex and Antigravity). `maxAge` asks Codex's app-server
    /// again once its last answer is that old (see `CodexUsage.refreshNow`).
    func refreshQuotas(maxAge: TimeInterval? = nil) {
        claudeUsage.refreshNow()
        codex.refreshNow(maxAge: maxAge)
        antigravityUsage.refreshNow()
        cliProxy.refreshNow()
    }

    /// The refresh button of a usage view: reads every account now and returns when Claude's and Codex's readings are in.
    func refreshQuotasManually() async {
        antigravityUsage.refreshNow(force: true)
        async let codexDone: Void = codex.refreshManually()
        async let hubsDone: Void = cliProxy.refreshManually()
        await claudeUsage.refreshManually()
        await codexDone
        await hubsDone
    }

    /// While a usage view is on screen: reads the limits when it opens and every two minutes after (slower when the energy
    /// plan takes it easy), so what you look at is current. Ends when the view goes away (its task is cancelled).
    func watchQuotas() async {
        while !Task.isCancelled {
            let interval = 120 * EnergyMonitor.shared.plan.slowdown
            refreshQuotas(maxAge: interval)
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }
    /// Past sessions and token usage for Claude Code and Codex, for the Agents tab.
    let history = AgentHistory()
    /// Configured accounts per agent (personal, work, etc.) and active defaults.
    let profiles = AgentProfileStore()
    /// Web search and webpage reading, available across all providers.
    let web = WebTools()
    /// Proactive assistance: evaluates screen context and offers assistance when appropriate.
    let thinkAlong = ThinkAlong()
    /// Nook as a friend: what he wears and the small moments he shares by himself (`AppModel+Buddy`).
    let buddy = BuddyService()
    /// Conversation state and history in chat.
    let chat = NookChat()
    /// Coding agents spawned and tracked by Nook in dedicated terminal windows.
    let workspace = WorkspaceManager()
    /// One notification per session and state: a turn that reports its end twice tells you once.
    var attentionLedger = AttentionLedger()
    /// Keeps the notices Nook gives by himself apart, so a busy hour does not become a stream of pop-ups.
    var noticePacer = NoticePacer(budget: InterruptionBudget(stored: UserDefaults.standard.data(forKey: InterruptionBudget.storageKey)))
    /// Every permission request from an agent, whether it arrives through hooks or from a session Nook runs.
    private(set) lazy var approvals = ApprovalCenter(hub: hub, workspace: workspace, bridge: .shared) { [weak self] tool, args, result in
        self?.store.audit(tool: tool, args: args, result: result)
    }
    /// The subscription limits of every agent account.
    var quota: QuotaService { QuotaService(hub: hub, codex: codex, antigravity: antigravityUsage) }
    /// Currently selected settings section.
    @Published var settingsSection: SettingsSection = .start
    /// A project Settings › Projects should show next (`openProjectSettings`); Settings takes it and clears it.
    @Published var settingsProjectScope: String?

    private(set) lazy var tools: NookTools = {
        let tools = NookTools(calendar: calendar, store: store, screen: screen) { [weak self] in
            self?.reloadLoops()
        }
        tools.mediaControl = { [weak self] action in
            switch action {
            case "next": self?.nowPlaying.control(.next)
            case "previous": self?.nowPlaying.control(.previous)
            default: self?.nowPlaying.control(.playPause)
            }
        }
        tools.screenSnapshot = { [weak self] in
            guard let self else { throw ScreenError.nothing }
            return try await self.screenSnapshot()
        }
        return tools
    }()

    /// Charts, mail drafts and the step-by-step plan: attached to the message currently being streamed.
    private(set) lazy var chatTools: [ToolSpec] = ChatTools.specs(
        onChart: { [weak self] chart in self?.attachToReply { $0.charts.append(chart) } },
        onMail: { [weak self] mail in
            self?.attachToReply { $0.mails.append(mail) }
            // "Maak hem korter": the new version takes the place of the draft that was still open.
            self?.chat.supersedeMails(by: mail)
        },
        mailAddress: { name in
            if let address = await ContactDirectory.mailAddress(for: name) { return address }
            return PrivateBrief.address(for: name, among: ReplyContext.briefAddresses)
        },
        // The organizer of an invitation: the first address of the first account Mail sends from.
        ownAddress: { ChatCaptureService.shared.mailBridge.accounts.first?.addresses.first ?? "" },
        // Only an answer in the chat holds a plan: a notch card or thinking along has no message for it.
        onPlan: { [weak self] steps in
            guard let self, let id = self.replyTarget else { return }
            self.chat.update(id) { $0.tasks = steps }
        }
    )

    /// What Nook learned about the user, stored next to the open loops (see `AppModel+Memory`).
    private(set) lazy var memory = NookMemory(store: store)
    /// remember, forget and recall_memory.
    private(set) lazy var memoryTools: [ToolSpec] = makeMemoryTools()
    /// get_settings, change_setting and open_settings (see `AppModel+SettingsTools`).
    private(set) lazy var settingsTools: [ToolSpec] = makeSettingsTools()
    /// schedule_task and list_scheduled_tasks: automations Nook Chat runs by itself (see `AppModel+ScheduleTools`).
    private(set) lazy var scheduleTools: [ToolSpec] = makeScheduleTools()

    /// Built-in Nook tools plus read tools for all enabled connectors.
    var allTools: [ToolSpec] {
        // Claude API uses Anthropic's native search tool; other providers use Nook's search tool.
        let ownSearch = settings.useLocal || settings.provider != .claude
        let webSpecs = settings.webSearch ? web.specs(includeSearch: ownSearch) : []
        var all: [ToolSpec] = tools.specs + chatTools + connectors.tools + musicTools + agentSessionTools
        if settings.useMemory { all += memoryTools }
        all += settingsTools
        all += scheduleTools
        all += webSpecs
        all += BrowserStore.tools
        all += EmbeddedAppStore.tools
        all += TerminalStore.shared.tools
        all += UIDriver.tools
        all += takeoverTools
        return all
    }
    private(set) lazy var brain = BrainService(settings: settings)

    /// All supported capabilities, including inactive connectors: displayed in Settings › Connectors.
    var knownTools: [ToolSpec] {
        var all: [ToolSpec] = tools.specs + chatTools + connectors.hubTools + memoryTools + settingsTools + scheduleTools + musicTools + agentSessionTools
        all += connectors.sources.flatMap { $0.tools }
        all += web.specs(includeSearch: true)
        all += BrowserStore.tools
        all += EmbeddedAppStore.tools
        all += TerminalStore.shared.tools
        all += UIDriver.tools
        all += takeoverTools
        return all
    }

    /// Tools available for a chat prompt: scoped to permitted sources and tracked via ledger
    /// to record what Nook inspected, returned, or failed.
    func scopedTools(_ scope: SourceScope, ledger: RetrievalLedger?) -> [ToolSpec] {
        allTools.filter { scope.allowsTool($0.name) }.compactMap { Self.restrictAccounts($0, to: scope) }.map { spec in
            // Read tools only; drawing a chart or drafting an email is not a retrieval tool (and never cached).
            guard spec.kind == .read, let ledger, SourceCatalog.source(forTool: spec.name) != nil else { return spec }
            let run = spec.run
            return ToolSpec(
                name: spec.name, description: spec.description, schema: spec.schema, kind: spec.kind,
                summarize: spec.summarize, tag: spec.tag,
                run: { input in
                    let output = try await ledger.run(tool: spec.name, input: input, operation: run)
                    return output
                }
            )
        }
    }

    /// A tool with an `account` field only offers the accounts this chat allows. With one left, the field disappears and
    /// that account is filled in; with none left, the tool is not offered at all. A call naming another account is refused.
    static func restrictAccounts(_ spec: ToolSpec, to scope: SourceScope) -> ToolSpec? {
        guard let service = SourceCatalog.source(forTool: spec.name),
              var properties = spec.schema["properties"] as? [String: Any],
              let field = properties["account"] as? [String: Any],
              let names = field["enum"] as? [String] else { return spec }
        let accounts = AccountRegistry.shared.accounts(for: service)
        let allowed = names.filter { name in AccountRegistry.match(name, in: accounts).map { scope.allowsAccount($0.id) } ?? true }
        guard !allowed.isEmpty else { return nil }
        guard allowed.count < names.count else { return spec }
        var schema = spec.schema
        if allowed.count == 1 {
            properties.removeValue(forKey: "account")
            schema["required"] = ((schema["required"] as? [String]) ?? []).filter { $0 != "account" }
        } else {
            var restricted = field
            restricted["enum"] = allowed
            properties["account"] = restricted
        }
        schema["properties"] = properties
        let run = spec.run
        let only = allowed.count == 1 ? allowed[0] : nil
        return ToolSpec(
            name: spec.name, description: spec.description, schema: schema, kind: spec.kind,
            summarize: { input in
                var filled = input
                if let only, filled["account"] == nil { filled["account"] = only }
                return spec.summarize(filled)
            },
            tag: spec.tag,
            run: { input in
                var filled = input
                if let only { filled["account"] = only }
                if let chosen = filled["account"] as? String, !allowed.contains(where: { $0.caseInsensitiveCompare(chosen) == .orderedSame }) {
                    throw NookError(tr("chat.account.notAllowed", chosen))
                }
                return try await run(filled)
            }
        )
    }

    /// Mock demo content for UI preview without real credentials.
    @Published var demoMode = false
    /// Integration progress for an agent profile (one-click setup in Agents tab or Settings).
    /// Per account (`AgentProfile.id`).
    @Published var agentConnect: [String: AgentConnectProgress] = [:]
    @Published var loops: [OpenLoop] = []
    @Published var upcoming: [CalEvent] = []

    var bag = Set<AnyCancellable>()
    var hotKeys: [HotKey] = []
    var watchTimer: Timer?
    var lastScreenHash: Int?
    var autoBusy = false
    /// Prompt was spoken: enables spoken voice response.
    var spokenRequest = false
    /// File from Shelf attached as prompt context.
    var attachment: (name: String, text: String, date: Date)? {
        didSet {
            attachmentName = attachment?.name
            // Images belong to the attachment they came with: another file (or none) leaves them behind.
            if attachment?.name != oldValue?.name { attachmentImages = [] }
        }
    }
    /// The picture itself when the attachment is an image (a dropped photo, a part of the screen), for brains that see.
    var attachmentImages: [ChatImage] = [] {
        didSet { attachmentIsImage = !attachmentImages.isEmpty }
    }
    @Published private(set) var attachmentIsImage = false
    /// Actions carried out in the last half hour, for "maak ongedaan".
    var recentActions: [(item: (tool: String, input: [String: Any], result: String), date: Date)] = []
    /// macOS's selection for "ask about a part of the screen" is open.
    var capturingScreenPart = false
    /// Attachment indicator for the input field: file currently included.
    @Published private(set) var attachmentName: String?
    /// Why the file you just attached to the chat could not be read; shown under the chat's box until you attach
    /// another, send, or close it.
    @Published var attachmentError: String?

    private init() {
        let viewModel = PanelViewModel()
        self.viewModel = viewModel
        notch = NotchController(viewModel: viewModel)
        // Every view of the app redraws when one of these changes. Launching sends dozens of changes in a row (each
        // connector, history, usage, the first screen read), so they are combined: the first change redraws at once, a
        // burst at most four times a second. A full redraw costs the main thread 150-500 ms in a Debug build, so a part
        // that changes often should not be here: the agent hub, the history, the screen context and the Codex and
        // Antigravity usage are `@Observable` (a hook event, new token counts, another window in front redraw only the
        // views that read what changed), and so should the others become, one at a time. Not the workspace: many views
        // read it through this model and redraw only when a session's status changes (below); observed per property they
        // follow every change of the session list instead, about ten times the main thread per change in another
        // session (`OtherSessionsStayCheap`).
        let children: [AnyPublisher<Void, Never>] = [
            nowPlaying.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            connectors.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            profiles.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            thinkAlong.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            memory.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(children)
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
        // The Agents list's rows read these besides the sessions themselves (your visits are applied after,
        // `AgentListEntries.seen`): any change makes them again (unthrottled,
        // so the list is never drawn from what they said before).
        let listInputs: [AnyPublisher<Void, Never>] = [
            history.changes.eraseToAnyPublisher(),
            profiles.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            FinishedSessions.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            workspace.settings.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(listInputs)
            .sink { [weak self] _ in self?.agentListGeneration &+= 1 }
            .store(in: &bag)
        // Nook's task ring reads the sessions Nook runs itself. The workspace changes with every streamed token, so only a
        // change in what a session asks of you (its status, an approval, a question) redraws the app.
        Publishers.CombineLatest3(workspace.$runs, workspace.$approvals, workspace.$questions)
            .map { runs, approvals, questions in
                // Plain values, not text: this runs for every change of the session list, and formatting a line per
                // session was a visible part of the main thread's time with many agents at work.
                runs.map { RunAskKey(id: $0.id, status: $0.status, archived: $0.archived,
                                     approvals: approvals[$0.id]?.count ?? 0, questions: questions[$0.id]?.count ?? 0) }
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
        // A chat that went on in the terminal after Nook last ran it: its new messages show up in the Nook session.
        history.sessionsPublisher.removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.followTerminalContinuations()
                self?.nameSessionsAfterAgents()
            }
            .store(in: &bag)
        // The same while the agent's own app or terminal works on it: each step it reports shows up, a few seconds apart.
        hub.sessionsPublisher.throttle(for: .seconds(2), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.followTerminalContinuations() }
            .store(in: &bag)
        // When accounts are added or removed, history immediately reloads from the correct directories.
        history.profiles = profiles.all
        profiles.$all.removeDuplicates().dropFirst().sink { [weak self] all in
            guard let self else { return }
            self.history.profiles = all
            self.history.refresh(minimumInterval: 0)
        }.store(in: &bag)
        // Tracks whether any conversation is active (for orb mood and idle notch state); chat handles messages directly.
        chat.$conversations.map { $0.contains { $0.busy } }.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
                if self.viewModel.state.isResting { self.viewModel.show(self.viewModel.state) }
            }
            .store(in: &bag)
        // The ring around Nook shows each conversation's status, and a Nook with news: redraw when one stops waiting for
        // you, is read or marked unread, not only when it starts or stops working.
        // Throttled first: `conversations` publishes for every streamed chunk, and the key walks every conversation.
        chat.$conversations.throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .map { $0.map { "\($0.id)|\($0.status)|\($0.unread)|\($0.archived)" } }.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
    }

    // MARK: Opstarten

    func start() {
        // First, so the player's answer (a cold AppleScript round trip) is already on its way while the rest starts up.
        nowPlaying.start()
        viewModel.app = self
        notch.start(app: self)

        reloadLoops()
        // A database that could not be opened as it was: said once, where you see it (`SQLiteRecovery`).
        watchStorageIncidents()

        // Always install newest hook script version so existing integrations stay up to date.
        _ = try? HookScript.install()
        hub.recap = recap
        workspace.recap = recap
        startWorkspace()
        ScheduledTaskStore.shared.attach(app: self)
        // Watches main for merged pull requests this build lacks (the update button in the panel footer).
        AppUpdater.shared.start()
        // And the programs Nook installed for you (GOWA, ACP agents, Antigravity).
        ToolUpdates.shared.start()
        CompanionServer.shared.attach(app: self)
        CompanionNotifier.shared.attach(app: self)
        // A macOS notification from before a restart still opens, answers or reads what it is about.
        SystemNotifier.shared.orphan = { [weak self] target, response in self?.answerOrphanNotification(target, response) }
        SystemNotifier.shared.start()
        // The session you open in Nook: its notification ("Claude Code is done") has been seen, so it goes.
        viewModel.$selectedAgentID
            .removeDuplicates()
            .sink { session in
                SystemNotifier.shared.withdraw(AgentStatusNotice.cardID(session: session))
                // A session Nook runs: the question it asked is in its conversation, now in front of you.
                if session.hasPrefix("run:") { SystemNotifier.shared.withdraw("wsquestion-" + session.dropFirst(4)) }
            }
            .store(in: &bag)
        // A bar above words you select anywhere in Nook asks Nook about them.
        SelectionAskController.shared.start(app: self)
        requestNotificationAccessIfNeeded()
        hub.onApproval = { [weak self] request in self?.presentApproval(request) }
        hub.onApprovalGone = { [weak self] id, message in self?.cardGone("approval-" + id, message: message) }
        hub.onQuestion = { [weak self] request in self?.presentQuestion(request) }
        hub.onQuestionGone = { [weak self] id, message in self?.cardGone("question-" + id, message: message) }
        hub.onAttention = { [weak self] session in self?.agentNeedsAttention(session) }
        hub.start()

        // Load agents, accounts and past sessions up front and keep them fresh in the background, so the Agents tab is
        // already filled the moment the notch opens instead of loading only then.
        history.refresh(minimumInterval: 0)
        Timer.scheduledCoalesced(withTimeInterval: 60) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // The scan of every agent's session files is seconds of disk work, and a session at work changes a file
                // every time, so all of it is built again. With the panel and Settings closed nobody sees it: they refresh
                // right away when opened, and the Agents tab keeps doing so every 30 seconds while it is open.
                guard Date().timeIntervalSince(self.lastHistoryRefresh) >= 120 * EnergyMonitor.shared.plan.slowdown - 5 else { return }
                self.lastHistoryRefresh = Date()
                self.adoptAccounts()
                self.history.refresh(showsProgress: false)
            }
        }

        // Agent start/stop events update the idle notch indicator. In no particular order: the hub lists working sessions by
        // their last event, so two agents at work swap places all the time, and each `show` redraws the notch and the main
        // window with an animation.
        hub.sessionsPublisher
            .map { sessions in sessions.map { "\($0.id)|\($0.status.label)|\($0.approvalID ?? "")" }.sorted() }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.viewModel.state.isResting else { return }
                self.viewModel.show(self.viewModel.state)
            }
            .store(in: &bag)

        // Wake word: only listen when enabled, and pause while Nook is already listening.
        wake.onWake = { [weak self] in self?.toggleVoice() }
        wake.onError = { [weak self] message in
            guard let self else { return }
            self.settings.wakeWord = false
            self.viewModel.present(self.errorCard(message))
        }
        settings.$wakeWord
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWakeWord() }
            .store(in: &bag)
        voice.$isListening
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
            .sink { [weak self] listening in if !listening { self?.updateWakeWord() } }
            .store(in: &bag)

        // Music playback changes update the idle notch indicator.
        nowPlaying.$current
            .map { $0?.isPlaying == true }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self else { return }
                let vm = self.viewModel
                if playing, case .idle = vm.state {
                    vm.show(.music)
                } else if !playing, vm.state.kind == "music" || vm.state.kind == "track" {
                    self.notch.cancelAnnouncement()
                    vm.show(.idle)
                }
            }
            .store(in: &bag)

        // Equalizer: listen to the player's real output while it plays, and stop as soon as it doesn't.
        nowPlaying.$current
            .map { info -> String? in
                guard let info, info.isPlaying else { return nil }
                return info.app == "Spotify" ? "com.spotify.client" : "com.apple.Music"
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { bundleID in
                if let bundleID { AudioLevelMonitor.shared.start(bundleID: bundleID) } else { AudioLevelMonitor.shared.stop() }
            }
            .store(in: &bag)
        // Nobody looks (display asleep, screen locked, away): the tap stops, and the bars hold still (`EqualizerBars`).
        EnergyMonitor.shared.$plan
            .map(\.nobodyLooks)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { AudioLevelMonitor.shared.setSuspended($0) }
            .store(in: &bag)

        // Track change: notch temporarily shows currently playing track.
        nowPlaying.$current
            .compactMap { $0 }
            .removeDuplicates { $0.title == $1.title && $0.artist == $1.artist && $0.app == $1.app }
            .filter(\.isPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] info in
                NookPresence.shared.trackChanged()
                self?.notch.announce(info)
            }
            .store(in: &bag)

        reloadHotKeys()

        // Connectors: local (calendar, reminders, notes, mail, browser, files, clipboard) and authenticated services.
        connectors.register([
            CalendarConnector(calendar: calendar),
            RemindersConnector(calendar: calendar),
            NotesConnector(),
            MailConnector(),
            BrowserConnector(),
            // The user's own browser through Nook's extension (Settings › Browser › Nook in your browser).
            BrowserExtensionConnector(),
            FilesConnector(),
            ClipboardConnector(),
            ChatInboxConnector(),
            // Apps without an API: their local database, read-only (Messages and WhatsApp need Full Disk Access).
            MessagesConnector(),
            WhatsAppConnector(),
            BearConnector(),
            ThingsConnector(),
            // Calls the Notetaker recorded.
            CallNotesConnector(),
            // The Mac itself: processor, memory, battery, disk.
            SystemConnector()
        ])
        connectors.register(CloudConnectors.makeAll())
        // The crypto portfolio (PortfolioConnector) is switched off for now: not registered, not in Settings.
        // MCP servers from Settings, kept in line when the user adds or removes one.
        connectors.syncMCP(MCPServerStore.shared.servers)
        MCPServerStore.shared.$servers
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] servers in self?.connectors.syncMCP(servers) }
            .store(in: &bag)
        connectors.start()
        BrowserExtensionService.shared.start(app: self)
        startWhatsApp()
        startChats()
        startFlow()
        startNotes()
        startWindowAttach()
        codex.homes = { [weak self] in
            guard let self else { return [] }
            return self.profiles.profiles(for: .codex).map { $0.homeURL }
        }
        codex.start()
        antigravityUsage.home = { [weak self] in self?.profiles.profiles(for: .antigravity).first?.homeURL ?? AgentKind.antigravity.defaultHome }
        // Signing in during an Antigravity session in Nook leaves its token in that account's profile folder.
        antigravityUsage.sessionProfiles = { [weak self] in
            let paths = AntigravityPaths(support: NookPaths.supportDirectory)
            return (self?.profiles.profiles(for: .antigravity) ?? []).map { paths.profile($0.id) }
        }
        antigravityUsage.start()
        claudeUsage.start()

        // How much Nook does by himself right now: the battery, the heat, the load and your choice in Settings › Maintenance › Energy.
        EnergyMonitor.shared.start(settings: settings)
        // How much room the coding agents may take: background when memory is tight, the youngest agents' commands wait
        // when the Mac swaps hard (`AgentGovernor`). It also resumes what an earlier Nook left paused.
        AgentGovernor.shared.start()
        AgentProcess.beforeStop = { AgentGovernor.shared.release(agent: $0) }
        // The pull request list stays current with its panel closed: a quiet read now and then, slower when saving energy.
        PullRequestStore.shared.followInBackground { [weak self] in !(self?.demoMode ?? true) }
        // The issues that need you, from every forge and tracker that is set up; a notice when one is assigned to you.
        if !demoMode { setUpIssues() }

        // Continuously index visible screen text locally so every query has immediate visual context.
        screenContext.enabled = { [weak self] in self?.settings.liveScreen ?? false }
        // What reads the cache between questions: Think Along, Double Tap's screen text and the screen with every question.
        screenContext.periodicReadsWanted = { [weak self] in
            guard let self else { return false }
            return self.settings.autoWatch || self.settings.screenWithEveryQuestion || DoubleTap.shared.enabled
        }
        settings.$liveScreen
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in
                guard let self else { return }
                if on && self.screenContext.hasPermission { self.screenContext.start() } else if !on { self.screenContext.stop() }
            }
            .store(in: &bag)

        if !settings.onboardingDone {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.presentWelcome() }
        } else if !settings.autoWatch, !UserDefaults.standard.bool(forKey: "thinkAlongIntro") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.presentThinkAlongIntro() }
        }

        Task { await refreshUpcoming() }
        Timer.scheduledCoalesced(withTimeInterval: 300) { [weak self] _ in
            Task { @MainActor in await self?.refreshUpcoming() }
        }

        // ThinkAlong: evaluates dwell time periodically, only while it is on (`startThinkAlongWatch`).
        startThinkAlongWatch()

        startBuddy()
        startQuietWatch()
    }

    // MARK: Stored state used by the extensions
    // Extensions cannot hold stored properties, so state that belongs to a feature lives here.

    /// The agent session open in the main window that Nook does not run itself ("live:<id>" or "past:<id>"), if any.
    @Published var selectedExternalSession: String?
    /// The first-run flow is showing in the main window.
    @Published var showOnboarding = false
    /// The usage modal (limits, cost, tokens) is open over the panel: from the footer's usage button, the command palette,
    /// search and the composer's limits.
    @Published var usageModalOpen = false
    /// The shortcut cheat sheet (`?`) is open (see `ShortcutCheatSheetView`).
    @Published var cheatSheetOpen = false

    /// Opens the usage modal; with `tab`, on that part (the limits, from "All limits").
    func openUsageModal(_ tab: UsageModalTab? = nil) {
        if let tab { UserDefaults.standard.set(tab.rawValue, forKey: UsageModalTab.storageKey) }
        usageModalOpen = true
    }
    /// The step the first-run flow opens on (0: the start; the empty Agents tab opens the coding agents step).
    @Published var onboardingStep = 0
    /// The Settings window (created on first use).
    var settingsWindow: NSWindow?
    /// Whether the Settings window shows its content: not while it is closed or minimized.
    let settingsPresence = WindowPresence()
    /// Tracks the message currently streaming per conversation, and its task. Multiple conversations can run concurrently.
    var replies: [UUID: UUID] = [:]
    var chatTasks: [UUID: Task<Void, Never>] = [:]
    /// Pending proactive offer awaiting response, displayed temporarily in Today.
    @Published var missedNudge: (line: String, card: NookCard, app: String, date: Date)?
    /// Proposal cards that move into the chat when the user types a reply on them, by card ID.
    var cardReplies: [String: () -> Void] = [:]
    /// The value a proposed action field had before the user first edited it ("message#step#field"), so running the
    /// plan teaches Nook the user's habits.
    var editOrigins: [String: String] = [:]
    /// How the notch behaves right now while you share your screen or sit in a meeting (`AppModel+Quiet`).
    @Published var quiet = QuietState.normal
    /// Nook's windows put away while it hides for a share or meeting, to bring back afterwards.
    var quietHiddenWindows: [NSWindow] = []
    /// How many views show what Nook notices about meetings and sharing right now (Settings › Notifications): while one is
    /// open the situation is read even when you chose to change nothing for it.
    var quietViewers = 0
    /// When the meeting and sharing situation was last read.
    var lastQuietTick: Date = .distantPast
    /// The timer's read of the meeting and sharing situation is under way on a background queue.
    var quietReading = false
    /// When the agent history was last refreshed by the timer.
    var lastHistoryRefresh: Date = .distantPast
}
