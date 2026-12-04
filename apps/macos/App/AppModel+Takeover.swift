import AppKit
import Foundation

/// Where a task Nook took over stands: one at a time, with Stop.
@MainActor
final class TakeoverState: ObservableObject {
    static let shared = TakeoverState()

    @Published fileprivate(set) var isRunning = false
    /// The step Nook is on, as the notch shows it.
    @Published fileprivate(set) var line = ""
    fileprivate var task: Task<String, Error>?
    /// The chat message that follows the task when it started from the notch.
    fileprivate var messageID: UUID?
    /// A checkpoint or a question that waits for the user's answer.
    fileprivate var decision: CheckedContinuation<Bool, Never>?
    /// Stop was asked for: also before the brain's run exists (while Nook still gathers the context).
    fileprivate var stopRequested = false
    /// The last window Nook read shows a cookie banner: its plain "Accept" runs without a question.
    fileprivate var cookieBanner = false
    /// The browser the task works in (the user's, not just the default one).
    fileprivate var browser: NSRunningApplication?
    /// The last control_ui calls, to notice the brain asking for the same steps over and over.
    fileprivate var recentSteps: [String] = []
    /// The window as read after the last control_ui, to notice steps that changed nothing.
    fileprivate var lastWindow = ""

    /// Stops the task: a question that waits is answered with no, the brain's run is cancelled.
    func stop() {
        stopRequested = true
        resolve(false)
        task?.cancel()
    }

    fileprivate func resolve(_ answer: Bool) {
        let pending = decision
        decision = nil
        pending?.resume(returning: answer)
    }
}

/// The conversations asked from the notch (the Double Tap field, a notice's field) that have not answered yet: their
/// answer, a question back or a plan that waits for a click comes back to the notch as a card (`AppModel.nookFinished`).
@MainActor
final class NotchFollow {
    static let shared = NotchFollow()
    var conversations: Set<UUID> = []
}

/// Taking over a task (`TakeoverPolicy`): "finish this for me", "order more coffee filters", "unsubscribe me from this".
///
/// - Start: the brain proposes `take_over` in the chat and the user approves it like any plan. The Double Tap key's field in
///   the notch is the same chat (`askFromQuickField`), so a task typed there is proposed the same way.
/// - Work: the chosen brain reads windows with `read_ui`, acts with `control_ui`, opens pages and apps, and reads again,
///   on its own. Nook's own violet cursor shows where it acts; most actions happen in the background (`UIDriver`).
///   The notch shows the current step in one slim line, with Stop.
/// - The point of no return: a step that pays, orders, sends, submits, deletes, books or signs waits for the user's yes
///   in a card. Card and social security numbers are never typed. Sign-in and payment details are left to the user
///   (`wait_for_user`).
/// - End: the brain's summary lands in the chat; success only counts when it says so after checking (`STATUS: DONE`).
extension AppModel {
    static let takeoverCardPrefix = "takeover-ask-"
    /// A finished conversation's notice, followed by the conversation's id: its field answers that conversation.
    static let nookReplyCardPrefix = "nookdone-reply-"

    /// Tools the brain uses during a task, as far as they are available.
    /// The calendar and reminders go through their own tools rather than clicks in their apps: what "More by itself"
    /// allows there then runs without a question (`allowedByAccess`).
    static let takeoverToolNames = ["read_ui", "look_ui", "control_ui", "open_url", "open_app", "search_web", "read_webpage", "recall_memory",
                                    "list_events", "create_event", "update_event", "create_reminder", "complete_reminder",
                                    "list_app_menu", "app_menu_command"]

    // MARK: Tools

    var takeoverTools: [ToolSpec] {
        [
            ToolSpec(
                name: TakeoverPolicy.toolName,
                description: "Lets Nook carry out a task on the Mac by itself, from start to finish, in the user's own apps and logged-in browser: ordering or buying something, booking, unsubscribing, filling out and sending a form, finishing what is on screen, changing a setting that takes several steps. Use it when the request takes many clicks across windows or web pages. Nook asks the user itself before anything that pays, orders, sends, deletes or books. Never use it to write or send an email: compose_mail drafts it in the chat and the user sends it from there. Give the task in the user's words, with every detail they gave.",
                schema: [
                    "type": "object",
                    "properties": ["task": ["type": "string", "description": "The task, complete, in the user's words, e.g. \"Bestel nieuwe koffiefilters bij bol.com, dezelfde als vorige keer\"."]],
                    "required": ["task"]
                ],
                kind: .action,
                summarize: { input in tr("takeover.plan", (input["task"] as? String) ?? "") },
                tag: { _ in (tr("takeover.tag"), .caution) },
                run: { [weak self] input in
                    guard let self else { throw NookError(tr("app.unavailable")) }
                    return try await self.takeOver((input["task"] as? String) ?? "")
                }
            )
        ]
    }

    /// The question to the user while a task runs: sign in, fill in payment details, make a choice. Run through the
    /// task's own `perform`, never offered in the chat.
    private var waitForUserTool: ToolSpec {
        ToolSpec(
            name: TakeoverPolicy.waitTool,
            description: "Asks the user to do one thing only they can do (sign in, enter payment details or a code, solve a captcha, make a choice) and waits until they say it is done. Say exactly what they should do, in their language.",
            schema: [
                "type": "object",
                "properties": ["request": ["type": "string", "description": "What the user should do, e.g. \"Log in bij bol.com in Safari\"."]],
                "required": ["request"]
            ],
            kind: .action,
            summarize: { input in (input["request"] as? String) ?? "" },
            tag: { _ in ("", .neutral) },
            run: { _ in "" }
        )
    }

    // MARK: Starting from the notch

    /// A double tap (or one tap) of the Double Tap key: a small field in the notch asks what Nook should do. It is the Nook
    /// chat's composer, with the model and what Nook may do by itself (⇧Tab) under the box. Escape, its cross or a click
    /// outside the notch closes it. A tap while a task runs stops it.
    func presentTakeoverPrompt() {
        if TakeoverState.shared.isRunning {
            TakeoverState.shared.stop()
            return
        }
        guard settings.brainReady else {
            presentSetupCard()
            return
        }
        let close = CardAction(label: tr("button.close"), outcome: .dismiss)
        let card = NookCard(
            id: Self.takeoverCardPrefix + UUID().uuidString,
            mood: .listen,
            context: tr("takeover.title"),
            title: tr("takeover.prompt.title"),
            detail: .none,
            primary: close,
            secondary: CardAction(label: "", outcome: .dismiss),
            // The line above, the box and the tray of choices under it, at the density you chose; the notch grows with a
            // longer text (`fitCompactCard`).
            contentHeight: (116 * CGFloat(NookTheme.density.textScale)).rounded(),
            input: true,
            inputPrompt: tr("takeover.prompt.title"),
            focusesInput: true,
            compact: true,
            escape: close
        )
        var shown = card
        // What you asked lately right away; what Nook could do with the window in front follows once it is read, and the
        // line above the field says where Nook will work and, once read, what it sees there.
        shown.suggestions = Self.cardSuggestions(scene: nil)
        shown.hint = Self.cardHint(app: DoubleTap.shared.askedInName ?? "", scene: nil)
        viewModel.show(.card(shown))
    }

    /// What Nook read in front as the Double Tap field opened (`DoubleTap.onScene`): the field, while it is still open,
    /// offers what Nook could do with it.
    func showDoubleTapScene(_ scene: DoubleTapScene) {
        guard case .card(var card) = viewModel.state, card.id.hasPrefix(Self.takeoverCardPrefix) else { return }
        let suggestions = Self.cardSuggestions(scene: scene)
        let hint = Self.cardHint(app: scene.app, scene: scene)
        guard suggestions != card.suggestions || hint != card.hint else { return }
        card.suggestions = suggestions
        card.hint = hint
        viewModel.updateCard(card)
    }

    private static func cardHint(app: String, scene: DoubleTapScene?) -> CardHint {
        let hint = DoubleTapLogic.hint(app: app, scene: scene, language: I18n.shared.currentLanguage)
        return CardHint(text: hint.text, symbol: hint.symbol, badge: hint.badge)
    }

    private static func cardSuggestions(scene: DoubleTapScene?) -> [CardSuggestion] {
        guard DoubleTap.shared.suggests else { return [] }
        let language = I18n.shared.currentLanguage
        let selectionLanguage = scene.flatMap { DoubleTapLogic.language(of: $0.selection) }
        return DoubleTapLogic.suggestions(for: scene, recents: DoubleTap.shared.recents, language: language,
                                          selectionLanguage: selectionLanguage)
            .map { CardSuggestion(text: $0.text, symbol: $0.symbol) }
    }

    /// What was typed in the notch's quick field: a new conversation in the Nook chat, through the same path as a message
    /// typed there (`handleUserText`), so the quick field can do everything the chat can. The notch stays small while
    /// Nook works; the answer arrives as a card with View, and opening the notch yourself shows the chat.
    func askFromQuickField(_ text: String) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return }
        DoubleTap.shared.remember(request)
        viewModel.show(.idle)
        Task { @MainActor [weak self] in
            // Where it goes depends on the words and on what is in front: with text selected, "korter" rewrites it; in an
            // empty reply box, "zeg dat ik morgen kom" is the reply (`DoubleTapLogic.route`).
            let scene = await DoubleTap.shared.currentScene()
            self?.carryOut(request, route: DoubleTapLogic.route(request, scene: scene))
        }
    }

    /// Starts what the Double Tap field asked, the way `route` says. Writing and editing wait until the app you were in has
    /// the keyboard back (at most a second); without a cursor or document there, the request goes to the chat after all.
    private func carryOut(_ request: String, route: DoubleTapRoute) {
        switch route {
        case .edit:
            // "Punt 5 moet dit worden", "verwijder de laatste zin": the part is changed in the document in front,
            // selected and typed over like a person would.
            DoubleTap.shared.edit(request: request, after: 1) { [weak self] in self?.askInNotch(request) }
        case .fill:
            // "Vul het formulier in": the empty fields of the form in front.
            DoubleTap.shared.fill(request: request, after: 1)
        case .write:
            // "Schrijf een sollicitatiebrief", "vertaal dit", "korter" over a selection: typed where your cursor is.
            DoubleTap.shared.write(request: request, after: 1) { [weak self] in self?.askInNotch(request) }
        case .ask:
            askInNotch(request)
        }
    }

    /// A new conversation in the Nook chat for what was asked in the notch, followed there: its steps in the slim line,
    /// then its answer, question or plan as a card. Asked with Double Tap, the window that was in front goes with it (a
    /// screenshot with dates, a mail, a page), so "put this in my calendar" works without a cursor in a text, and Nook asks
    /// back when the window leaves something open.
    private func askInNotch(_ request: String) {
        let conversation = chat.startNew()
        NotchFollow.shared.conversations.insert(conversation)
        guard let app = DoubleTap.shared.takeAskedIn(), settings.screenWorkAllowed else {
            handleUserText(request, reveal: false, note: DoubleTapLogic.notchAnswerNote)
            followInNotch()
            return
        }
        // The window goes with the question, so the question is screen work: on the screen brain when one keeps the screen
        // on this Mac. The chat's own task inherits the choice from here.
        let worker = settings.screenWorker
        let looking = Task { @MainActor [weak self] in
            let note = await self?.attachFrontWindow(app) ?? ""
            guard let self, !Task.isCancelled else { return }
            let asked = [note, DoubleTapLogic.notchAnswerNote].filter { !$0.isEmpty }.joined(separator: " ")
            ScreenBrain.$routed.withValue(worker) { self.handleUserText(request, reveal: false, note: asked) }
            self.followInNotch()
        }
        viewModel.showWork(tr("doubletap.step.looking", app.localizedName ?? "")) { [weak self] in
            looking.cancel()
            self?.viewModel.endWork()
        }
    }

    /// The window of `app` the user was looking at as the chat's attachment: its text, what Nook reads in a picture of it,
    /// and the picture itself for brains that see, like ⌥-dragging Nook onto it. Returns what the brain is told about it,
    /// or "" when Nook may not read that app or found nothing in its window.
    private func attachFrontWindow(_ app: NSRunningApplication) async -> String {
        guard let bundle = app.bundleIdentifier, !ScreenReader.excludedBundles.contains(bundle) else { return "" }
        let windows = screenContext.windows.filter { $0.bundleID == bundle }
        let window = windows.first { $0.isFront } ?? windows.first
        var image: ChatImage?
        var recognized = ""
        // In a browser with Nook's extension, the page's whole text (also below the fold), read while the picture is taken.
        async let page = DoubleTap.shared.pageText(of: app)
        if let shot = await ScreenReader.windowImage(of: app) {
            // A full-window JPEG encode takes tens of milliseconds: off the main thread.
            image = await Task.detached(priority: .userInitiated) { [cg = shot.image] in ChatImage.encode(cg) }.value
            recognized = (try? await ScreenReader.recognize(shot.image)) ?? ""
        }
        // A small brain on this Mac reads only so much: the window's text takes a part of what fits, not all of it.
        let profile = ScreenBrain.$routed.withValue(settings.screenWorker) { settings.brainProfile }
        let limit = profile.isSmall
            ? DoubleTapLogic.promptBudget(contextTokens: profile.contextTokens, outputTokens: profile.maxOutputTokens, systemChars: 0) / 4
            : DoubleTapLogic.maxWindowText
        let text = DoubleTapLogic.windowText(shown: window?.text ?? "", recognized: recognized, page: await page ?? "",
                                             limit: limit)
        guard !text.isEmpty || image != nil else { return "" }
        let appName = app.localizedName ?? bundle
        let title = window?.title ?? ""
        let name = title.isEmpty ? appName : "\(appName) — \(title)"
        attachment = (name, text, Date())
        attachmentImages = image.map { [$0] } ?? []
        return DoubleTapLogic.windowNote(window: name)
    }

    /// What was typed in the field of a finished conversation's notice (often the answer to a question Nook asked back):
    /// the next message in that conversation, followed in the notch like the quick field, so the chat does not open.
    func answerFromNotice(_ text: String, conversation id: UUID) {
        let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return }
        guard chat.conversation(id) != nil else {
            askFromQuickField(answer)
            return
        }
        guard settings.brainReady else {
            presentSetupCard()
            return
        }
        viewModel.show(.idle)
        NookPresence.shared.heard()
        chat.select(id)
        NotchFollow.shared.conversations.insert(id)
        ask(answer, in: id, reveal: false, note: DoubleTapLogic.notchAnswerNote)
        followInNotch()
    }

    /// While Nook answers what was typed in the quick field, the notch shows how it gets there in one slim line with
    /// Stop, from the moment you send: that it thinks, what it looks at, then the answer as it is written. The answer
    /// itself arrives as a card with View (`nookFinished`).
    private func followInNotch() {
        guard let conversation = chat.activeID, chat.isBusy(conversation) else { return }
        let thinking = tr("chat.thinking") + "…"
        viewModel.showWork(thinking) { [weak self] in self?.stop(conversation: conversation) }
        Task { @MainActor [weak self] in
            var shown = thinking
            while !Task.isCancelled {
                guard let self, self.chat.isBusy(conversation) else { break }
                if let id = self.replies[conversation], let message = self.chat.message(id) {
                    let line = DoubleTapLogic.progressLine(text: message.text, status: message.status)
                    if !line.isEmpty, line != shown {
                        shown = line
                        self.viewModel.showWork(line) { [weak self] in self?.stop(conversation: conversation) }
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            // Only the line goes: the card with the answer, or anything else shown since, stays.
            guard let self, case .done(let current) = self.viewModel.state, current == shown else { return }
            self.viewModel.endWork()
        }
    }

    // MARK: Running

    /// Carries out one task and returns the brain's summary. Throws when it could not, or when the user stopped it.
    /// `messageID`: the chat message that follows the task's steps.
    func takeOver(_ task: String, messageID: UUID? = nil) async throws -> String {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { throw NookError(tr("takeover.noTask")) }
        // Taking over reads the screen at every step: on the screen brain when one keeps the screen on this Mac.
        if ScreenBrain.routed == nil, let worker = settings.screenWorker {
            return try await ScreenBrain.$routed.withValue(worker) { try await takeOver(task, messageID: messageID) }
        }
        let state = TakeoverState.shared
        // One mouse and one keyboard: not while a coding agent has the screen (`take_over_screen`).
        guard !state.isRunning, WorkspaceBridge.shared.screenHolder == nil else { throw NookError(tr("takeover.busy")) }
        state.isRunning = true
        state.stopRequested = false
        state.messageID = messageID
        state.cookieBanner = false
        state.recentSteps = []
        state.lastWindow = ""
        UIDriver.onAct = { point, label in TakeoverCursor.shared.move(to: point, label: label) }
        defer {
            state.isRunning = false
            state.resolve(false)
            state.task = nil
            state.messageID = nil
            state.browser = nil
            UIDriver.onAct = nil
            TakeoverCursor.shared.hide()
            viewModel.endWork()
        }
        updateTakeover(tr("takeover.starting"))
        store.audit(tool: TakeoverPolicy.toolName, args: task, result: "")

        // What Nook already knows: the app in front (not Nook itself), its text and a picture of it, the user's memories.
        let own = ProcessInfo.processInfo.processIdentifier
        // Started from Nook's own panel or chat: the window right behind it is what the task is about.
        let front = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == own ? nil : $0 }
            ?? UIDriver.frontmostOther()
        let screenAllowed = settings.liveScreen && !settings.privateSources.contains(SourceCatalog.screen)
        var screen = ""
        var windowTitle = ""
        if screenAllowed, let bundle = front?.bundleIdentifier {
            let windows = screenContext.windows.filter { $0.bundleID == bundle }
            let window = windows.first { $0.isFront } ?? windows.first
            screen = settings.shielded(window?.text ?? "")
            windowTitle = settings.shielded(window?.title ?? "")
        }
        var images: [ChatImage] = []
        if screenAllowed, let front, let shot = await ScreenReader.windowImage(of: front, scale: 1),
           let image = await Task.detached(priority: .userInitiated, operation: { [cg = shot.image] in ChatImage.encode(cg) }).value {
            images = [image]
        }
        let memories = recalledMemories(for: task, scope: .automatic, tools: []).map(\.text)
        state.browser = UIDriver.userBrowser()
        let prompt = TakeoverPolicy.prompt(task: task, frontApp: front?.localizedName ?? "", window: windowTitle, screen: screen,
                                           memories: memories, dates: ChatIntent.dateSheet(),
                                           browser: state.browser?.localizedName ?? "")

        // Sources kept on this Mac stay out of reach of an external brain here too (the screen, when it is one of them).
        let available = scopedTools(SourceScope.automatic.keepingLocal(settings.privateSources), ledger: nil)
        guard available.contains(where: { $0.name == "read_ui" }), available.contains(where: { $0.name == "control_ui" }) else {
            throw NookError(tr("takeover.screenPrivate"))
        }
        let tools = Self.takeoverToolNames.compactMap { name in available.first { $0.name == name } }.map(followed).map(inBrowser)
            + [waitForUserTool]
        if state.stopRequested { throw NookError(tr("takeover.stopped")) }
        let run = Task { @MainActor [weak self] () throws -> String in
            guard let self else { throw CancellationError() }
            // What look_ui sees goes to a brain that can see, when the screen may go to this brain at all.
            return try await self.brain.runTask(system: TakeoverPolicy.system, prompt: prompt, tools: tools, images: images,
                                                perform: { [weak self] tool, input in
                                                    guard let self else { return ("Nook is not available.", true) }
                                                    return await self.performTakeoverStep(tool, input, tools: tools)
                                                },
                                                pictures: { screenAllowed ? UIDriver.takePicture().map { [$0] } ?? [] : [] })
        }
        state.task = run
        let text: String
        do {
            text = try await withTaskCancellationHandler { try await run.value } onCancel: { run.cancel() }
        } catch {
            if run.isCancelled || error is CancellationError {
                store.audit(tool: TakeoverPolicy.toolName, args: task, result: "gestopt")
                throw NookError(tr("takeover.stopped"))
            }
            throw error
        }
        let result = TakeoverPolicy.outcome(of: text)
        store.audit(tool: TakeoverPolicy.toolName, args: task, result: String(describing: result.outcome))
        switch result.outcome {
        case .done:
            NookPresence.shared.celebrate()
            return result.summary.isEmpty ? tr("takeover.done") : result.summary
        case .couldNot(let reason):
            throw NookError(result.summary.isEmpty ? tr("takeover.couldNot", reason) : result.summary)
        case .unconfirmed:
            return (result.summary.isEmpty ? "" : result.summary + "\n\n") + tr("takeover.unconfirmed")
        }
    }

    /// One action of the brain: refused, asked first, or run, with the step in the notch.
    private func performTakeoverStep(_ tool: String, _ input: [String: Any], tools: [ToolSpec]) async -> (output: String, isError: Bool) {
        guard let spec = tools.first(where: { $0.name == tool }) else { return ("Unknown tool \(tool).", true) }
        if tool == TakeoverPolicy.waitTool {
            let request = (input["request"] as? String) ?? ""
            updateTakeover(tr("takeover.waiting"))
            let done = await askTakeoverUser(title: tr("takeover.wait.title"), line: request, yes: tr("takeover.wait.yes"))
            return done
                ? ("The user says it is done. Read the window again (read_ui) and continue.", false)
                : ("The user stopped the task. Summarize what is done and what is left, and end with STATUS: COULD_NOT — stopped by the user.", false)
        }
        if let refusal = TakeoverPolicy.refusal(tool: tool, input: input) { return (refusal, true) }
        let state = TakeoverState.shared
        // The same steps a third time in a row: they do not work this way, and the brain is told to find another.
        let stepKey = tool + ":" + Self.json(input)
        if tool == UIDriver.controlTool {
            if TakeoverPolicy.isRepeat(stepKey, after: state.recentSteps) { return (TakeoverPolicy.repeatRefusal, true) }
            state.recentSteps = Array((state.recentSteps + [stepKey]).suffix(4))
        }
        let summary = spec.summarize(input)
        // A click on a point is judged by what is there: the button under it, read from the app in front.
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // What the level chosen in the composer allows (an event of your own on "More by itself") needs no question.
        if !allowedByAccess(tool, input),
           let line = TakeoverPolicy.checkpoint(tool: tool, input: input, summary: summary,
                                                cookieBanner: TakeoverState.shared.cookieBanner,
                                                labelAt: { x, y in front.flatMap { UIDriver.label(at: CGPoint(x: x, y: y), pid: $0) } },
                                                focusedLabel: { front.flatMap { UIDriver.focusedLabel(pid: $0) } }) {
            updateTakeover(tr("takeover.waiting"))
            let yes = await askTakeoverUser(title: tr("takeover.check.title"), line: line, yes: tr("takeover.check.yes"))
            guard yes else {
                store.audit(tool: tool, args: Self.json(input), result: "geweigerd door gebruiker")
                return ("The user said no to this step; it did not run. Do not try it another way. Summarize what is done and what is left, and end with STATUS: COULD_NOT — the user declined.", false)
            }
        }
        updateTakeover(summary)
        let args = Self.json(input)
        do {
            let result = try await spec.run(input)
            store.audit(tool: tool, args: args, result: result)
            if tool == UIDriver.readTool { state.cookieBanner = TakeoverPolicy.showsCookieBanner(result) }
            // After the mouse and keyboard: the window as it is now goes with the result, so the brain sees what its
            // steps did without a round of its own, and hears it when they changed nothing.
            if tool == UIDriver.controlTool || tool == TakeoverPolicy.menuTool,
               let read = tools.first(where: { $0.name == UIDriver.readTool }) {
                let app = (input["app"] as? String) ?? ""
                if let window = try? await read.run(app.isEmpty ? [:] : ["app": app]) {
                    let shielded = settings.shielded(window)
                    let unchanged = !state.lastWindow.isEmpty && shielded == state.lastWindow
                    state.lastWindow = shielded
                    state.cookieBanner = TakeoverPolicy.showsCookieBanner(shielded)
                    return (TakeoverPolicy.afterAction(result, window: shielded, unchanged: unchanged), false)
                }
            }
            return (result, false)
        } catch {
            store.audit(tool: tool, args: args, result: "FOUT: \(error.localizedDescription)")
            return ("Error: \(error.localizedDescription)", true)
        }
    }

    /// A read tool that also shows in the notch what Nook looks at.
    private func followed(_ spec: ToolSpec) -> ToolSpec {
        guard spec.kind == .read else { return spec }
        return ToolSpec(name: spec.name, description: spec.description, schema: spec.schema, kind: spec.kind,
                        summarize: spec.summarize, tag: spec.tag,
                        run: { [weak self] input in
                            self?.updateTakeover(spec.summarize(input))
                            return try await spec.run(input)
                        })
    }

    /// Web pages open in the user's browser (the one they have open), not in whatever the default browser is.
    private func inBrowser(_ spec: ToolSpec) -> ToolSpec {
        guard spec.name == "open_url" else { return spec }
        return ToolSpec(name: spec.name, description: "Opens a web URL (https) in the user's browser.", schema: spec.schema,
                        kind: spec.kind, summarize: spec.summarize, tag: spec.tag,
                        run: { input in
                            guard let browser = TakeoverState.shared.browser, let bundle = browser.bundleURL,
                                  let text = input["url"] as? String, let url = URL(string: text),
                                  ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
                                return try await spec.run(input)
                            }
                            let configuration = NSWorkspace.OpenConfiguration()
                            configuration.activates = true
                            _ = try await NSWorkspace.shared.open([url], withApplicationAt: bundle, configuration: configuration)
                            return "Opened in \(browser.localizedName ?? "the browser")"
                        })
    }

    /// The step in the notch's slim line and in the chat message that follows the task.
    private func updateTakeover(_ line: String) {
        let state = TakeoverState.shared
        let clean = Self.firstLine(line)
        state.line = clean
        viewModel.showWork(clean) { TakeoverState.shared.stop() }
        if let id = state.messageID { chat.update(id) { $0.status = clean } }
    }

    /// A card that waits for the user's yes or no (a checkpoint, or something only they can do). No after ten minutes
    /// without an answer, on Esc, and when the task is stopped.
    private func askTakeoverUser(title: String, line: String, yes: String) async -> Bool {
        let state = TakeoverState.shared
        let token = "takeover-check-" + UUID().uuidString
        viewModel.register("\(token)#yes") { TakeoverState.shared.resolve(true) }
        viewModel.register("\(token)#no") { TakeoverState.shared.resolve(false) }
        let no = CardAction(label: tr("takeover.check.no"), outcome: .callback("\(token)#no", ""))
        // The whole step, wrapped: what the user approves must be all there is to read.
        let lines = max(1, line.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, Int(ceil(Double($1.count) / 58.0))) })
        let card = NookCard(
            id: token,
            mood: .waiting,
            context: tr("takeover.title"),
            title: title,
            detail: .note(line, label: tr("takeover.check.step")),
            primary: CardAction(label: yes, outcome: .callback("\(token)#yes", "")),
            secondary: no,
            // Header, title and buttons, the step's lines, and the "Step" label under it with the room above it.
            contentHeight: 124 + CGFloat(min(lines, 8)) * 20 + 30,
            escape: no,
            status: CardStatus(text: tr("card.status.approval"), tone: .waiting)
        )
        let timeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000_000)
            guard !Task.isCancelled else { return }
            TakeoverState.shared.resolve(false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                state.resolve(false)
                state.decision = continuation
                // The task waits on this answer: it shows in a meeting too, where other cards wait.
                viewModel.presentUrgent(card, evenWhenHeld: true)
            }
        } onCancel: {
            Task { @MainActor in TakeoverState.shared.resolve(false) }
        }
    }

    // MARK: Answers in the notch

    /// A card for what you asked from the notch: over a resting notch (also in a meeting, you are waiting for it), else
    /// in line behind what shows now.
    func showInNotch(_ card: NookCard) {
        if notchFreeForNotice { viewModel.show(.card(card)) } else { viewModel.present(card) }
    }

    /// A plan Nook proposes for what you asked from the notch and that waits for your click (the access you chose does
    /// not cover it): its steps with Run, the field to answer instead, and View for the conversation.
    func notchPlanCard(_ message: ChatMessage, conversation: UUID) -> NookCard {
        let token = Self.nookReplyCardPrefix + conversation.uuidString + "/" + UUID().uuidString
        let steps = planSteps(message.actions)
        let blocked = message.actionProblems.contains { !$0.isEmpty }
        let title = message.text.isEmpty ? tr("app.plan.title") : String(message.text.prefix(300))
        let titleLines = max(1, min(6, Int(ceil(Double(title.count) / 52.0))))
        viewModel.register("\(token)#run") { [weak self] in self?.runPlanInNotch(message.id) }
        viewModel.register("\(token)#open") { [weak self] in self?.openConversation(conversation) }
        let later = CardAction(label: tr("nooks.later"), outcome: .dismiss)
        // A step that cannot run as it is (a missing field, a source that is off) is fixed in the chat.
        let primary = blocked ? CardAction(label: tr("nooks.view"), outcome: .callback("\(token)#open", ""))
            : CardAction(label: tr("app.plan.run"), outcome: .callback("\(token)#run", ""), symbol: "play.fill")
        return NookCard(
            id: token,
            mood: .waiting,
            context: tr(steps.count == 1 ? "app.plan.steps.one" : "app.plan.steps.many", steps.count),
            title: title,
            detail: .steps(steps),
            primary: primary,
            secondary: later,
            contentHeight: min(470, 150 + CGFloat(titleLines) * 22 + CGFloat(min(steps.count, 6)) * 30),
            input: true,
            inputPrompt: tr("nooks.replyPrompt"),
            focusesInput: false,
            more: blocked ? [] : [CardAction(label: tr("nooks.view"), outcome: .callback("\(token)#open", ""))],
            escape: later,
            status: CardStatus(text: tr("card.status.approval"), tone: .waiting)
        )
    }

    /// Run on a plan card in the notch: the plan runs in its conversation, a task Nook takes over shows its steps in the
    /// slim line, and the outcome comes back to the notch.
    func runPlanInNotch(_ id: UUID) {
        runPlan(id)
        followPlanInNotch(id)
    }

    /// Waits for a running plan and brings its outcome to the notch: a short one in the slim line, a longer one or a
    /// failure as a card.
    func followPlanInNotch(_ id: UUID) {
        Task { @MainActor [weak self] in
            while self?.chat.message(id)?.planState == .running {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard let self, let message = self.chat.message(id) else { return }
            switch message.planState {
            case .done(let summary) where summary.count > 90:
                self.showInNotch(self.answerCard(summary))
            case .done(let summary):
                if self.notchFreeForNotice { self.viewModel.finish(summary) }
            case .failed(let failure):
                self.showInNotch(self.errorCard(failure))
            default:
                break
            }
        }
    }

    nonisolated static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return String(line.trimmingCharacters(in: .whitespaces).prefix(120))
    }
}
