import AppKit
import ApplicationServices
import Combine
import NaturalLanguage

/// Double Tap: tap the chosen key twice (right ⌘ by default) and a small field in the notch asks what Nook should do
/// (`onAsk`). Typing "fill in the form" there (`DoubleTapLogic.asksToFill`) fills the empty fields of the form or reply
/// box in front with what Nook remembers about you and the text on screen (`fill(request:)`). See `DoubleTapLogic` for
/// the rules of filling. Asking it to write ("schrijf een sollicitatiebrief", "translate this", `DoubleTapLogic.asksToWrite`)
/// types the text where the cursor is, in any app: a Word document, a mail, a note, a chat (`write(request:)`). Asking it
/// to change a part that is there ("punt 5 moet dit worden", "maak de tweede alinea korter", `DoubleTapLogic.asksToEdit`)
/// finds that part in the document, selects it with the accessibility layer, the mouse or the keyboard, and types the new
/// text over it (`edit(request:)`). Anything else goes to the chat, where Nook can take the task over with mouse and keyboard.
/// No cursor in a text is needed: the window that was in front when you tapped (a screenshot with dates, a mail, a page)
/// goes to the chat with the request (`takeAskedIn`), so "zet dit in mijn agenda" works, and Nook asks back when it is unclear.
///
/// - The key is watched with NSEvent `flagsChanged` monitors only: no event tap, so no Input Monitoring prompt.
/// - Fields are read and written through the accessibility layer of the app in front; Nook never presses Return and never
///   types into a password field or into apps that hold passwords or run commands (`UIControl.isBlocked`).
/// - Every step (reading the app, thinking, what Nook is about to type) shows in the notch with Stop (`onStep`).
///   The result comes where Double Tap was asked, as a card that lists every step of the run with what Nook typed,
///   changed or filled in, so you can check it (`run`, `presentRun`).
/// - The result is a card in the notch with what was filled, Undo (which empties the fields again) and, when the form has
///   a send button, Send: the form is only sent when the user presses it there. Buttons that pay, order or delete are
///   never offered.
@MainActor
final class DoubleTap: ObservableObject {
    static let shared = DoubleTap()

    /// On by default: two taps of a key alone do nothing else on a Mac.
    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "doubleTapEnabled"); refresh() }
    }
    @Published var key: FlowKey {
        didSet { defaults.set(key.rawValue, forKey: "doubleTapKey"); refresh() }
    }
    @Published private(set) var isFilling = false
    /// The run Nook is on, or the last one, with every step and what it typed, changed or filled in: its result card
    /// shows it (`presentRun`), so you can check what happened.
    @Published private(set) var run: DoubleTapRun?

    /// Nook's brain: system prompt, question, timeout, longest answer in tokens (nil: the brain's short default) → the
    /// answer, or nil. Set by `AppModel`.
    var ask: ((String, String, Double, Int?) async -> String?)?
    /// How many characters a prompt next to this system prompt may take on the brain Double Tap runs on
    /// (`DoubleTapLogic.promptBudget`). Set by `AppModel`; unlimited without it.
    var budget: (String) -> Int = { _ in DoubleTapLogic.unlimited }
    /// Gets the brain ready while the user types the request (loads a model on this Mac, opens the connection), so the
    /// answer does not wait for it. Set by `AppModel`.
    var warmUp: (() -> Void)?
    /// What Nook remembers about the user, as the active brain may see it.
    var facts: () -> [String] = { [] }
    /// The text Nook read on screen in this app (bundle id), as the active brain may see it.
    var screenText: (String) -> String? = { _ in nil }
    /// The form's own text (its labels and questions, `DoubleTapLogic.formText`) as the active brain may see it; nil
    /// when the screen is a source the brain may not read. Set by `AppModel`.
    var formText: (String) -> String? = { $0 }
    /// Shows the result as a card that waits for the user. Set by `AppModel`; without it the result is a toast.
    var present: ((DoubleTapOutcome) -> Void)?
    /// The notch asks what Nook should do (`AppModel.presentTakeoverPrompt`): on a double tap, and on one tap when
    /// `taskOnTap` is on.
    var onAsk: (() -> Void)?
    /// The step Nook is on, in the notch with Stop (`AppModel.startDoubleTap`); without it the pill shows the step.
    var onStep: ((String) -> Void)?
    /// The steps are over; `last` is the last step shown, so a result shown since is left alone.
    var onStepsEnd: ((_ last: String) -> Void)?
    /// Shows how a run ended where Double Tap was asked (a card in the notch, also with the notch off): the result,
    /// every step, what Nook typed, and the result's own action (Undo, Open Settings). Set by `AppModel`; without it
    /// the result is a toast.
    var presentRun: ((DoubleTapRun, NookToastAction?) -> Void)?
    /// What is on the clipboard, as the active brain may see it ("punt 5 moet dit worden" after copying the new text).
    var clipboardText: () -> String? = { nil }
    /// Nook's own cursor where it acts in the document (screen point, top-left origin), and nil when it is done.
    var showCursor: ((CGPoint?, String) -> Void)?
    /// The app that was in front when the notch asked what Nook should do, and when: a request without a cursor in a
    /// text (put the dates on this screenshot in my calendar) is about what is in its window (`takeAskedIn`).
    private var askedIn: (app: NSRunningApplication, date: Date)?
    /// Writes a line to the audit log: what was asked, what happened.
    var record: ((_ args: String, _ result: String) -> Void)?
    /// What is in front as the field opens (a selection, a reply box, a form, dates), read just after it: the field
    /// offers what Nook could do with it (`DoubleTapLogic.suggestions`). Set by `AppModel`.
    var onScene: ((DoubleTapScene) -> Void)?
    /// The last requests typed in the field, newest first: they come back as chips.
    @Published private(set) var recents: [String] {
        didSet { defaults.set(recents, forKey: "doubleTapRecents") }
    }
    private var sceneTask: Task<Void, Never>?
    /// What was in front as the field opened, once read, for the app it was read in: where a request goes depends on it
    /// (`DoubleTapLogic.route`).
    private var scene: (value: DoubleTapScene, pid: pid_t, date: Date)?
    /// The form the extension read in the browser as the field opened (`readScene`): a request that follows soon uses it
    /// instead of reading the page again (`DoubleTapLogic.pageReuseWindow`).
    private var pageRead: (task: Task<DoubleTapPage?, Never>, browser: String, pid: pid_t, date: Date)?
    /// The field offers what Nook could do with what is in front, and what you asked lately (Settings › Assistant).
    /// Off forgets the requests it kept.
    @Published var suggests: Bool {
        didSet {
            defaults.set(suggests, forKey: "doubleTapSuggests")
            if !suggests { recents = [] }
        }
    }
    /// One tap gives Nook a task (Settings › Shortcuts).
    @Published var taskOnTap: Bool {
        didSet { defaults.set(taskOnTap, forKey: "takeoverOnTap") }
    }

    /// A local model may take a while on a long form; past this the double tap gives up.
    static let deadline: Double = 60
    /// How long what Nook is about to type or change stays in the notch before it does, so Stop can still keep it out:
    /// long enough to see it start, short enough not to feel slow.
    static let previewPause: UInt64 = 250_000_000
    /// The longest answer, in tokens, for writing at the cursor and editing: a letter or a few pages. A brain's short
    /// default (600 tokens) would cut a letter off halfway; a small model on this Mac keeps its own, lower limit.
    static let longAnswer = 4_000
    /// A brain that refuses a prompt faster than this did not think about it: it was too long after all.
    static let quickRefusal: TimeInterval = 4

    private let defaults = UserDefaults.standard
    private var gesture = DoubleTapGesture()
    /// Counts taps, so a single tap knows whether a second one followed.
    private var tapCount = 0
    private var monitors: [Any] = []
    private var task: Task<Void, Never>?
    private let pill = FlowPill()
    /// The last step shown, for `onStepsEnd`.
    private var lastStep = ""

    private init() {
        enabled = defaults.object(forKey: "doubleTapEnabled") as? Bool ?? true
        key = FlowKey(rawValue: defaults.string(forKey: "doubleTapKey") ?? "") ?? .rightCommand
        taskOnTap = defaults.object(forKey: "takeoverOnTap") as? Bool ?? true
        recents = defaults.stringArray(forKey: "doubleTapRecents") ?? []
        suggests = defaults.object(forKey: "doubleTapSuggests") as? Bool ?? true
    }

    /// A request typed in the field (or picked from its chips): offered again next time.
    func remember(_ request: String) {
        guard suggests else { return }
        recents = DoubleTapLogic.remembering(request, in: recents)
    }

    /// Flow owns a key it dictates with: holding it and tapping it both mean something there.
    var conflictsWithFlow: Bool {
        FlowStore.shared.enabled && FlowStore.shared.key == key
    }

    /// At launch (after the app finished launching), and whenever Double Tap, its key or Flow's key changes.
    func refresh() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        gesture.interrupt()
        tapCount += 1
        guard enabled else { return }
        // Monitors added while the app is still launching never receive events: try again once it runs.
        guard NSApp?.isRunning == true else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.refresh()
            }
            return
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            let info = (event.keyCode, event.modifierFlags.rawValue)
            MainActor.assumeIsolated { self?.handle(keyCode: info.0, rawFlags: info.1) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            let info = (event.keyCode, event.modifierFlags.rawValue)
            MainActor.assumeIsolated { self?.handle(keyCode: info.0, rawFlags: info.1) }
            return event
        }) { monitors.append(local) }
    }

    private func handle(keyCode: UInt16, rawFlags: UInt) {
        guard keyCode == key.keyCode else {
            gesture.interrupt()
            tapCount += 1
            return
        }
        guard !conflictsWithFlow else { return }
        let flags = NSEvent.ModifierFlags(rawValue: rawFlags)
        let others: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
        let down = key.isDown(rawFlags: rawFlags)
        let held = flags.intersection(others).subtracting(Self.modifier(of: key))
        let alone = (down ? held.isEmpty : flags.intersection(others).isEmpty) && NSEvent.pressedMouseButtons == 0
        let now = ProcessInfo.processInfo.systemUptime
        let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        // A new press of the key ends the wait of an earlier single tap, also when its release comes late.
        if down { tapCount += 1 }
        switch gesture.update(down: down, alone: alone, at: now, lastKeyDown: now - sinceKey) {
        case .double:
            tapCount += 1
            // Nook asks what to do rather than guessing that a form must be filled in; "fill in the form" is one answer.
            if let onAsk {
                noteAskedIn()
                onAsk()
            } else {
                fill()
            }
        case .tap:
            // One tap: give Nook a task, once it is clear no second tap follows.
            tapCount += 1
            let tap = tapCount
            guard taskOnTap, onAsk != nil else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(DoubleTapGesture.window * 1_000_000_000) + 50_000_000)
                guard let self, self.tapCount == tap else { return }
                self.noteAskedIn()
                self.onAsk?()
            }
        case .none:
            break
        }
    }

    /// Remembers the app in front as the notch asks what Nook should do; Nook itself does not count.
    private func noteAskedIn() {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own else { return }
        askedIn = (app, Date())
        warmUp?()
        readScene(of: app)
    }

    /// The app the field was just opened over, for the line above the field; nil when it was opened from Nook itself.
    var askedInName: String? {
        guard let askedIn, Date().timeIntervalSince(askedIn.date) < 2 else { return nil }
        return askedIn.app.localizedName
    }

    /// Reads what is in front of the user in `app` (its focused text, its selection, the empty fields of its window, the
    /// text Nook may see there) for the field's suggestions and the line above it. In a browser with Nook's extension
    /// the page agent reads the tab in one call. Apps Nook never types in (password managers, terminals) are not read:
    /// the line says so.
    private func readScene(of app: NSRunningApplication) {
        sceneTask?.cancel()
        pageRead = nil
        scene = nil
        let appName = app.localizedName ?? ""
        // Read also with the suggestions off: the line above the field says what Nook sees there.
        guard onScene != nil else { return }
        let pid = app.processIdentifier
        let bundle = app.bundleIdentifier ?? ""
        guard !UIControl.isBlocked(app: appName, bundleID: app.bundleIdentifier) else {
            // After the field is shown, which follows this call.
            sceneTask = Task { @MainActor [weak self] in self?.found(DoubleTapScene(app: appName, bundleID: bundle, blocked: true), pid: pid) }
            return
        }
        let windowText = screenText(bundle) ?? ""
        // In a browser with Nook's extension, the page agent tells in one call what the tab in front holds; a request to
        // fill it in that follows soon uses the same read.
        let pageTask = Self.extensionClient(for: app).map { browser in
            let task = Task { await Self.readPage(in: browser) }
            pageRead = (task, browser.id, pid, Date())
            return task
        }
        sceneTask = Task { @MainActor [weak self] in
            if let pageTask, let page = await pageTask.value {
                guard let self, !Task.isCancelled else { return }
                var scene = DoubleTapLogic.scene(of: page, app: appName, bundleID: bundle)
                scene.windowText = windowText
                self.found(scene, pid: pid)
                return
            }
            guard !Task.isCancelled else { return }
            guard AXIsProcessTrusted() else {
                self?.found(DoubleTapScene(app: appName, bundleID: bundle, windowText: windowText), pid: pid)
                return
            }
            var scene = await Task.detached(priority: .userInitiated) { () -> DoubleTapScene in
                AutocompleteField.wake(pid: pid, bundleID: bundle)
                var scene = DoubleTapScene.readFocus(pid: pid)
                // A selection or a reply box says enough; a form is only walked when it can matter.
                if scene.selection.isEmpty, let form = DoubleTapForm.read(pid: pid), !form.focusIsSecure {
                    scene.emptyFields = DoubleTapLogic.candidates(form.fields.map(\.field)).filter(\.isEmpty).count
                }
                return scene
            }.value
            guard let self, !Task.isCancelled else { return }
            scene.app = appName
            scene.bundleID = bundle
            scene.windowText = windowText
            self.found(scene, pid: pid)
        }
    }

    /// What is in front was read: kept for where the request goes, and shown in the field's suggestions.
    private func found(_ value: DoubleTapScene, pid: pid_t) {
        scene = (value, pid, Date())
        onScene?(value)
    }

    /// What was in front of the app the field was opened over, for where a request goes (`DoubleTapLogic.route`). Waits up
    /// to `wait` seconds for a read still going on (a request typed or picked right away); nil when the field was opened
    /// from Nook itself, or when what was read is stale or of another app.
    func currentScene(wait: Double = 0.4) async -> DoubleTapScene? {
        guard let askedIn, Date().timeIntervalSince(askedIn.date) < 5 * 60 else { return nil }
        let until = Date().addingTimeInterval(wait)
        while scene == nil, sceneTask != nil, Date() < until, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        guard let scene, scene.pid == askedIn.app.processIdentifier, Date().timeIntervalSince(scene.date) < 5 * 60 else { return nil }
        return scene.value
    }

    /// The app that was in front when the notch last asked what Nook should do, once: a later request is about whatever
    /// is in front then. Nil after a few minutes, or when that app has quit since.
    func takeAskedIn() -> NSRunningApplication? {
        defer { askedIn = nil }
        guard let askedIn, Date().timeIntervalSince(askedIn.date) < 5 * 60, !askedIn.app.isTerminated else { return nil }
        return askedIn.app
    }

    private static func modifier(of key: FlowKey) -> NSEvent.ModifierFlags {
        switch key {
        case .rightOption: return .option
        case .rightCommand: return .command
        case .rightControl: return .control
        case .fn: return .function
        }
    }

    // MARK: Filling

    /// Fills the form in front. `request`: what the user typed in the notch ("vul het formulier in met mijn werkadres");
    /// `delay`: time for the app the user was in to get the keyboard back after the notch's field closed. A request while
    /// Nook is still filling is ignored: two answers would land in the same fields.
    func fill(request: String = "", after delay: Double = 0) {
        start(request: request, after: delay) { [weak self] in await self?.runFill(request: request) }
    }

    /// Writes what the user asked for ("schrijf een sollicitatiebrief", "vertaal dit naar het Engels") where the cursor
    /// is, in whatever app is in front: a document, a mail, a note, a chat. Selected text is replaced. `fallback` runs
    /// when there is no cursor in a text to write at, so the request goes to the chat instead of getting lost.
    func write(request: String, after delay: Double = 0, fallback: (() -> Void)? = nil) {
        start(request: request, after: delay) { [weak self] in await self?.runWrite(request: request, fallback: fallback) }
    }

    /// Changes the part of the document in front that the user names ("punt 5 moet dit worden", "verwijder de laatste
    /// zin"): selected and typed over the way a person would. When the brain finds nothing to change it writes at the cursor
    /// instead; `fallback` runs when there is no document to edit, so the request goes to the chat (and from there to a
    /// task Nook takes over) instead of getting lost.
    func edit(request: String, after delay: Double = 0, fallback: (() -> Void)? = nil) {
        start(request: request, after: delay) { [weak self] in await self?.runEdit(request: request, fallback: fallback) }
    }

    /// Stop in the notch: the brain's answer is no longer typed.
    func stop() {
        task?.cancel()
    }

    private func start(request: String, after delay: Double, _ body: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        run = DoubleTapRun(request: request)
        task = Task { @MainActor [weak self] in
            if delay > 0 { await Self.focusBack(within: delay) }
            guard let self else { return }
            self.isFilling = true
            await body()
            // A way out without a result of its own (Stop, no app in front) still ends the run.
            let stopped = Task.isCancelled
            self.finishRun(stopped ? .stopped : .info, tr(stopped ? "doubletap.run.stopped" : "doubletap.run.ended"))
            self.isFilling = false
            self.endSteps()
            self.task = nil
        }
    }

    /// Waits until the keyboard is back in the app the user was in, after the field in Nook's panel had it: as soon as it
    /// is (often within a tenth of a second), at most `limit` seconds and never less than `minimumWait`. Writing at the
    /// cursor reads the focus of the whole Mac; read while Nook still held it, the request would go to the chat instead.
    private static func focusBack(within limit: Double) async {
        let own = ProcessInfo.processInfo.processIdentifier
        try? await Task.sleep(nanoseconds: minimumWait)
        guard AXIsProcessTrusted() else {
            try? await Task.sleep(nanoseconds: UInt64(max(0, limit - 0.06) * 1_000_000_000))
            return
        }
        let until = Date().addingTimeInterval(limit)
        while Date() < until, !Task.isCancelled {
            let focused = await Task.detached(priority: .userInitiated) { focusedAppPID() }.value
            if let focused, focused != own { return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    /// The shortest wait before reading the app the user was in: the notch's field closes in one frame or two.
    private static let minimumWait: UInt64 = 60_000_000

    /// The app that has the keyboard on this Mac, asked of the accessibility layer, or nil when it does not say.
    private nonisolated static func focusedAppPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(system, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success else { return nil }
        return pid
    }

    /// Shows what Nook is doing now: in the notch when the app shows it there, else in the pill.
    private func step(_ line: String) {
        lastStep = line
        run?.step(line)
        if let onStep { onStep(line) } else { pill.show(.message(line)) }
    }

    /// The result: it ends the run, which keeps its steps, and shows where Double Tap was asked, with every step and
    /// what Nook typed (`presentRun`), and the result's own action (Undo, Open Settings).
    private func report(_ kind: NookToastKind, _ title: String, detail: String? = nil, action: NookToastAction? = nil) {
        finishRun(Self.outcome(of: kind), title, detail: detail ?? "")
        // The step line goes first, so the result does not wait behind it.
        endSteps()
        if let presentRun, let run {
            presentRun(run, action)
        } else {
            ToastCenter.shared.show(title, detail: detail, kind: kind, action: action)
        }
    }

    private func finishRun(_ outcome: DoubleTapRun.Outcome, _ result: String, detail: String = "") {
        run?.finish(outcome, result: result, detail: detail)
    }

    private static func outcome(of kind: NookToastKind) -> DoubleTapRun.Outcome {
        switch kind {
        case .success: return .done
        case .info: return .info
        case .warning, .error: return .failed
        }
    }

    /// The request goes to the chat after all, which follows it in the notch itself.
    private func handOff(_ fallback: () -> Void) {
        finishRun(.info, tr("doubletap.run.chat"))
        fallback()
    }

    private func endSteps() {
        pill.hide()
        if !lastStep.isEmpty { onStepsEnd?(lastStep) }
        lastStep = ""
    }

    private func runFill(request: String) async {
        guard ask != nil else { return report(.warning, tr("doubletap.noBrain")) }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let appName = app.localizedName ?? ""
        guard !UIControl.isBlocked(app: appName, bundleID: app.bundleIdentifier) else {
            return report(.info, tr("doubletap.blocked", appName))
        }
        run?.app = appName
        step(tr("doubletap.step.reading", appName))
        // A browser with Nook's extension: the page agent reads and fills the form in the tab in front, also without
        // access to the accessibility layer.
        if let browser = Self.extensionClient(for: app), await fillInBrowser(request: request, app: app, browser: browser) {
            return
        }
        guard !Task.isCancelled else { return }
        guard AXIsProcessTrusted() else {
            return report(.warning, tr("doubletap.noAccess"), action: NookToastAction(title: tr("doubletap.openSettings")) {
                SystemPermission.accessibility.openSettings()
            })
        }
        DoubleTapForm.wake(app)
        // A document or a text that is not a form (Word, Pages, a note): "fill this in" writes at the cursor there.
        let pid = app.processIdentifier
        guard let form = await Task.detached(priority: .userInitiated, operation: { DoubleTapForm.read(pid: pid) }).value else {
            return await writeInstead(request: request, app: app, otherwise: tr("doubletap.noField"))
        }
        if form.focusIsSecure { return report(.info, tr("doubletap.secure")) }
        let fields = DoubleTapLogic.candidates(form.fields.map(\.field))
        guard DoubleTapLogic.hasRoom(fields) else {
            // Every field is filled. In a text box or document (Word's page is one big text area) the cursor is where
            // the text goes; in a form whose fields are all filled, there is nothing to do.
            let focus = form.fields.first(where: \.field.focused)?.field
            guard focus?.isMultiline ?? true else { return report(.info, tr("doubletap.nothingEmpty")) }
            return await writeInstead(request: request, app: app, otherwise: tr("doubletap.nothingEmpty"))
        }

        step(tr("doubletap.step.fields", fields.count))
        let screen = screenText(app.bundleIdentifier ?? "") ?? ""
        // The labels and questions around the fields: on a web page they are often not the field's own label.
        let reads = formText(DoubleTapLogic.formText(form.pieces, fields: fields)) ?? ""
        let facts = facts()
        let reply = await answer(DoubleTapLogic.system) { budget in
            DoubleTapLogic.prompt(app: appName, window: form.title, fields: fields, facts: facts, screen: screen,
                                  request: request, form: reads, budget: budget)
        }
        guard !Task.isCancelled else { return }
        guard let reply else { return report(.warning, tr("doubletap.failed")) }
        let values = DoubleTapLogic.values(from: reply, fields: fields)
        guard !values.isEmpty else {
            // Say what Nook needed, so the next try can give it ("vul in met mijn werkadres") or memory can keep it.
            let missing = DoubleTapLogic.missing(from: reply)
            return report(.info, tr("doubletap.nothing"),
                          detail: missing.isEmpty ? tr("doubletap.nothing.hint") : tr("doubletap.nothing.missing", missing))
        }

        // The fields may have changed while the brain thought: write only where the same app is still in front.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return report(.info, tr("doubletap.moved"))
        }
        step(tr("doubletap.working"))
        var written: [DoubleTapForm.Entry] = []
        var pasted = false
        for field in fields {
            guard let value = values[field.id], form.fields.indices.contains(field.source) else { continue }
            let entry = form.fields[field.source]
            if DoubleTapForm.write(value, to: entry) {
                written.append(entry)
            } else if field.focused, case .pasted = FlowPaste.insert(value) {
                // Some editors (Electron, custom text views) take pasted text but refuse a written value.
                pasted = true
            }
        }
        let count = written.count + (pasted ? 1 : 0)
        guard count > 0 else { return report(.warning, tr("doubletap.writeFailed", appName)) }
        let filled = fields.compactMap { field in values[field.id].map { (label: field.label, value: $0) } }
        let undo: (() -> Void)? = written.isEmpty ? nil : {
            for entry in written { _ = DoubleTapForm.write("", to: entry) }
        }
        var submit: DoubleTapOutcome.Submit?
        if let button = form.submit {
            submit = DoubleTapOutcome.Submit(label: button.label) {
                // Pressed from the card: the same app must still run, and the button must still be there to press.
                guard NSRunningApplication(processIdentifier: pid) != nil else { return false }
                return AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success
            }
        }
        presentFilled(DoubleTapOutcome(app: appName, count: count, filled: filled, undo: undo, submit: submit))
    }

    /// The fields are filled: the card that shows what, with Undo and the form's own Send, or a toast without it.
    private func presentFilled(_ outcome: DoubleTapOutcome) {
        let appName = outcome.app
        let count = outcome.count
        let filled = outcome.filled
        let undo = outcome.undo
        let submit = outcome.submit
        let title = count == 1 ? tr("doubletap.filledOne", appName) : tr("doubletap.filled", count, appName)
        for item in filled { run?.check(item.label.isEmpty ? tr("doubletap.card.field") : item.label, item.value) }
        if let present {
            // The card shows what was filled in; the run keeps it with its steps for the open notch.
            finishRun(.done, title, detail: tr(submit == nil ? "doubletap.notSent" : "doubletap.card.check"))
            present(outcome)
        } else {
            report(.success, title, detail: tr("doubletap.notSent"), action: undo.map { undo in
                NookToastAction(title: tr("doubletap.undo"), perform: undo)
            })
        }
    }

    /// Asks the brain with a prompt built for what fits on it (`budget`, from the system prompt). A small brain that
    /// refuses it right away (still too long, as a model on this Mac counts tokens its own way) gets one more try with
    /// half as much, rather than the request failing.
    private func answer(_ system: String, maxTokens: Int? = nil, _ build: (Int) -> String) async -> String? {
        guard let ask else { return nil }
        let budget = self.budget(system)
        let started = Date()
        if let reply = await ask(system, build(budget), Self.deadline, maxTokens) { return reply }
        guard !Task.isCancelled, budget < DoubleTapLogic.unlimited, Date().timeIntervalSince(started) < Self.quickRefusal else {
            return nil
        }
        return await ask(system, build(budget / 2), Self.deadline, maxTokens)
    }

    // MARK: In a browser, through Nook's extension

    /// The browser in front, when Nook's extension runs there and is connected: the side panel need not be open.
    private static func extensionClient(for app: NSRunningApplication) -> BrowserExtensionClient? {
        let service = BrowserExtensionService.shared
        guard service.enabled else { return nil }
        return DoubleTapLogic.browserClient(appName: app.localizedName ?? "", bundleID: app.bundleIdentifier,
                                            appPID: app.processIdentifier, clients: service.connected)
    }

    /// The form in the browser's tab in front, or nil when the extension could not read it (asleep, paused, a page the
    /// browser keeps to itself), so the accessibility layer reads it instead.
    private static func readPage(in browser: BrowserExtensionClient) async -> DoubleTapPage? {
        let read = await BrowserExtensionService.shared.hub.call("form", params: ["front": true], browser: browser.id,
                                                                 timeout: DoubleTapLogic.browserReadTimeout)
        return read.ok ? DoubleTapLogic.page(fromJSON: read.text) : nil
    }

    /// Fills the form in the browser's tab in front through the extension: one call reads it, one more fills every field.
    /// False when the extension could not read the page, so the accessibility layer takes over; true when this ran to a
    /// result of its own. A site you switched Nook off for in the extension, or Nook paused there, stays untouched.
    private func fillInBrowser(request: String, app: NSRunningApplication, browser: BrowserExtensionClient) async -> Bool {
        let appName = app.localizedName ?? ""
        let hub = BrowserExtensionService.shared.hub
        // The form as the field opened a moment ago, else read now. A brake (paused, site off) shows in a fresh read only.
        var cached = await takePageRead(pid: app.processIdentifier, browser: browser.id)
        guard !Task.isCancelled else { return true }
        if cached == nil {
            let read = await hub.call("form", params: ["front": true], browser: browser.id, timeout: DoubleTapLogic.browserReadTimeout)
            guard !Task.isCancelled else { return true }
            if DoubleTapLogic.extensionRefused(read.error) {
                report(.info, tr("doubletap.browser.off", appName))
                return true
            }
            cached = read.ok ? DoubleTapLogic.page(fromJSON: read.text) : nil
        }
        guard let page = cached else { return false }
        if page.focusIsSecure {
            report(.info, tr("doubletap.secure"))
            return true
        }
        let fields = DoubleTapLogic.candidates(page.fields)
        // No empty field on the page: a text box or a document is where the cursor writes, through the general path.
        guard DoubleTapLogic.hasRoom(fields) else { return false }

        step(tr("doubletap.step.fields", fields.count))
        let screen = screenText(app.bundleIdentifier ?? "") ?? ""
        let reads = formText(DoubleTapLogic.formText(page.pieces, fields: fields)) ?? ""
        let facts = facts()
        let reply = await answer(DoubleTapLogic.system) { budget in
            DoubleTapLogic.prompt(app: appName, window: page.title, fields: fields, facts: facts, screen: screen,
                                  request: request, form: reads, budget: budget)
        }
        guard !Task.isCancelled else { return true }
        guard let reply else {
            report(.warning, tr("doubletap.failed"))
            return true
        }
        let values = DoubleTapLogic.values(from: reply, fields: fields)
        guard !values.isEmpty else {
            let missing = DoubleTapLogic.missing(from: reply)
            report(.info, tr("doubletap.nothing"),
                   detail: missing.isEmpty ? tr("doubletap.nothing.hint") : tr("doubletap.nothing.missing", missing))
            return true
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            report(.info, tr("doubletap.moved"))
            return true
        }
        step(tr("doubletap.working"))
        let payload = DoubleTapLogic.fillValues(values, fields: fields, page: page)
        let result = await hub.call("fill", params: ["front": true, "values": payload], browser: browser.id,
                                    timeout: DoubleTapLogic.browserFillTimeout)
        // Paused or switched off since the form was read as the field opened: the page stays as it is.
        if DoubleTapLogic.extensionRefused(result.error) {
            report(.info, tr("doubletap.browser.off", appName))
            return true
        }
        let written = Set(result.ok ? DoubleTapLogic.written(fromFill: result.text) : [])
        guard !written.isEmpty else {
            report(.warning, tr("doubletap.writeFailed", appName))
            return true
        }
        record?(request, "\(written.count) fields filled in \(appName) via the browser extension")
        let filledFields = fields.filter { values[$0.id] != nil && page.refs.indices.contains($0.source) && written.contains(page.refs[$0.source]) }
        let filled = filledFields.compactMap { field in
            values[field.id].map { (label: DoubleTapLogic.shownLabel(field.label), value: $0) }
        }
        // Undo puts back what each field held, in the same tab.
        let before = filledFields.map { ["ref": page.refs[$0.source], "value": $0.value] }
        let undo: () -> Void = {
            Task { _ = await hub.call("fill", params: ["front": true, "values": before], browser: browser.id,
                                      timeout: DoubleTapLogic.browserFillTimeout) }
        }
        var submit: DoubleTapOutcome.Submit?
        if let button = page.submit {
            submit = DoubleTapOutcome.Submit(label: button.label) {
                // Pressed from the card: the page agent clicks the form's own button in the same tab.
                Task { _ = await hub.call("click", params: ["front": true, "ref": button.ref], browser: browser.id, timeout: 10) }
                return true
            }
        }
        presentFilled(DoubleTapOutcome(app: appName, count: written.count, filled: filled, undo: undo, submit: submit))
        return true
    }

    /// The form read as the field opened, once, when it is still fresh and of the same browser and app.
    private func takePageRead(pid: pid_t, browser: String) async -> DoubleTapPage? {
        guard let read = pageRead else { return nil }
        pageRead = nil
        guard DoubleTapLogic.reusesPage(readAt: read.date, browser: read.browser, pid: read.pid, now: Date(),
                                        nowBrowser: browser, nowPID: pid) else { return nil }
        return await read.task.value
    }

    /// What the user is writing in, in the browser's tab in front, read by the page agent. `.refused` when the user's own
    /// brake there (Nook paused in that browser, the site switched off) keeps Double Tap off the page.
    private enum BrowserFocus {
        case focus(DoubleTapPageFocus)
        case refused
        case unknown
    }

    private static func readFocus(in browser: BrowserExtensionClient) async -> BrowserFocus {
        let read = await BrowserExtensionService.shared.hub.call("focus", params: ["front": true], browser: browser.id,
                                                                 timeout: DoubleTapLogic.browserReadTimeout)
        if DoubleTapLogic.extensionRefused(read.error) { return .refused }
        guard read.ok, let focus = DoubleTapLogic.focus(fromJSON: read.text) else { return .unknown }
        return .focus(focus)
    }

    /// The text of the page in the browser's tab in front (its main part), read by the page agent, as the brain may see
    /// it: nil without the extension there, or when the screen is a source this brain may not read.
    func pageText(of app: NSRunningApplication) async -> String? {
        guard let browser = Self.extensionClient(for: app) else { return nil }
        return await pageText(in: browser)
    }

    private func pageText(in browser: BrowserExtensionClient) async -> String? {
        let read = await BrowserExtensionService.shared.hub.call(
            "read", params: ["front": true, "plain": true, "limit": DoubleTapLogic.pageTextLimit], browser: browser.id,
            timeout: DoubleTapLogic.browserReadTimeout)
        guard read.ok else { return nil }
        let text = DoubleTapLogic.pageText(read.text)
        return text.isEmpty ? nil : formText(text)
    }

    // MARK: Writing at the cursor

    private func runWrite(request: String, fallback: (() -> Void)?) async {
        guard ask != nil else { return report(.warning, tr("doubletap.noBrain")) }
        let own = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own else {
            return noCursor(fallback)
        }
        let appName = app.localizedName ?? ""
        guard !UIControl.isBlocked(app: appName, bundleID: app.bundleIdentifier) else {
            return report(.info, tr("doubletap.write.blocked", appName))
        }
        run?.app = appName
        step(tr("doubletap.step.reading", appName))
        // A browser with Nook's extension: the page agent reads the text the cursor is in and writes there, also without
        // access to the accessibility layer and without the clipboard.
        if let browser = Self.extensionClient(for: app) {
            switch await Self.readFocus(in: browser) {
            case .refused:
                return report(.info, tr("doubletap.browser.off", appName))
            case .focus(let focus) where focus.secure:
                return report(.info, tr("doubletap.secure"))
            case .focus(let focus) where focus.takesText:
                guard !Task.isCancelled else { return }
                let screen = await pageText(in: browser) ?? screenText(app.bundleIdentifier ?? "") ?? ""
                return await write(request: request, at: Self.spot(focus, screen: screen), in: app, browser: browser)
            case .focus, .unknown:
                // No text field has the keyboard on the page (or the extension could not tell): the accessibility layer
                // looks, as in any other app.
                break
            }
        }
        guard !Task.isCancelled else { return }
        guard AXIsProcessTrusted() else {
            return report(.warning, tr("doubletap.noAccess"), action: NookToastAction(title: tr("doubletap.openSettings")) {
                SystemPermission.accessibility.openSettings()
            })
        }
        DoubleTapForm.wake(app)
        guard let cursor = await Self.cursor(in: app) else { return noCursor(fallback) }
        await write(request: request, at: Self.spot(cursor, screen: screenText(app.bundleIdentifier ?? "") ?? ""), in: app)
    }

    /// Where Double Tap writes: the text around the cursor, the selection, and what is on screen.
    private struct WriteSpot {
        var window: String
        var before: String
        var after: String
        var selected: String
        var screen: String
        /// In a browser tab: the field the page agent read, so the text goes there through the extension.
        var page: DoubleTapPageFocus?
    }

    private static func spot(_ cursor: AutocompleteFieldSnapshot, screen: String) -> WriteSpot {
        WriteSpot(window: cursor.windowTitle ?? "", before: cursor.before, after: cursor.after, selected: cursor.selectedText,
                  screen: screen)
    }

    private static func spot(_ focus: DoubleTapPageFocus, screen: String) -> WriteSpot {
        WriteSpot(window: focus.title, before: focus.before, after: focus.after, selected: focus.selected, screen: screen,
                  page: focus)
    }

    // MARK: Editing what is there

    private func runEdit(request: String, fallback: (() -> Void)?) async {
        guard ask != nil else { return report(.warning, tr("doubletap.noBrain")) }
        let own = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own else { return noCursor(fallback) }
        let appName = app.localizedName ?? ""
        guard !UIControl.isBlocked(app: appName, bundleID: app.bundleIdentifier) else {
            return report(.info, tr("doubletap.write.blocked", appName))
        }
        run?.app = appName
        step(tr("doubletap.step.reading", appName))
        // A browser with Nook's extension: the page agent reads the text being edited (a mail, a post, a text area) and
        // changes the parts there, without the accessibility layer, the mouse or the clipboard.
        if let browser = Self.extensionClient(for: app) {
            switch await Self.readFocus(in: browser) {
            case .refused:
                return report(.info, tr("doubletap.browser.off", appName))
            case .focus(let focus) where focus.secure:
                return report(.info, tr("doubletap.secure"))
            case .focus(let focus) where focus.takesText && !focus.text.isEmpty:
                guard !Task.isCancelled else { return }
                return await editInBrowser(request: request, focus: focus, app: app, browser: browser, fallback: fallback)
            case .focus, .unknown:
                break
            }
        }
        guard !Task.isCancelled else { return }
        guard AXIsProcessTrusted() else {
            return report(.warning, tr("doubletap.noAccess"), action: NookToastAction(title: tr("doubletap.openSettings")) {
                SystemPermission.accessibility.openSettings()
            })
        }
        DoubleTapForm.wake(app)
        let pid = app.processIdentifier
        let document = await Task.detached(priority: .userInitiated) { () -> DoubleTapDocument? in
            DoubleTapForm.focusIsSecure(pid: pid) ? nil : DoubleTapDocument.read(pid: pid)
        }.value
        guard let document else { return noCursor(fallback) }
        await edit(request: request, document: document, in: app, fallback: fallback)
    }

    private func edit(request: String, document: DoubleTapDocument, in app: NSRunningApplication,
                      fallback: (() -> Void)?) async {
        let appName = app.localizedName ?? ""
        step(tr("doubletap.step.thinking", DoubleTapLogic.preview(request)))
        let screen = screenText(app.bundleIdentifier ?? "") ?? ""
        let clipboard = clipboardText() ?? ""
        let facts = facts()
        let reply = await answer(DoubleTapLogic.editSystem, maxTokens: Self.longAnswer) { budget in
            DoubleTapLogic.editPrompt(request: request, app: appName, window: document.title, document: document.text,
                                      cursor: document.selection, clipboard: clipboard, facts: facts, screen: screen,
                                      budget: budget)
        }
        guard !Task.isCancelled else { return }
        guard let reply else { return report(.warning, tr("doubletap.edit.failed")) }
        let (edits, missed) = DoubleTapLogic.edits(from: reply, in: document.text)
        guard !edits.isEmpty else {
            // The part is not there as the brain wrote it: the chat reads the window itself and takes it over.
            if missed > 0 {
                if let fallback { return handOff(fallback) }
                return report(.info, tr("doubletap.edit.notFound"))
            }
            // Nothing there to change: new text after all ("schrijf de inleiding"), else a task for the chat ("verander de
            // achtergrond in blauw"), which Nook can take over with mouse and keyboard.
            guard DoubleTapLogic.asksToWrite(request), let cursor = await Self.cursor(in: app) else { return noCursor(fallback) }
            return await write(request: request, at: Self.spot(cursor, screen: screen), in: app)
        }

        // What Nook is about to change stays in the notch for a moment, so Stop can still keep it out.
        step(tr("doubletap.step.editing", appName, DoubleTapLogic.editPreview(edits[edits.count - 1])))
        try? await Task.sleep(nanoseconds: Self.previewPause)
        guard !Task.isCancelled else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return report(.info, tr("doubletap.moved"))
        }
        // The user may have typed while the brain thought: find each part again in the document as it is now.
        guard let now = document.current() else { return report(.warning, tr("doubletap.edit.refused", appName)) }
        var fresh = document
        fresh.text = now
        let placed = edits.compactMap { edit -> DoubleTapEdit? in
            guard let range = DoubleTapLogic.locate(edit.find, in: now) else { return nil }
            return DoubleTapEdit(find: (now as NSString).substring(with: range), replace: edit.replace, range: range)
        }.sorted { $0.range.location > $1.range.location }

        var changed = 0
        for (index, edit) in placed.enumerated() {
            guard !Task.isCancelled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { break }
            step(tr("doubletap.step.editing", appName, DoubleTapLogic.editPreview(edit)))
            if await fresh.apply(edit, in: app, show: { [weak self] point, label in self?.showCursor?(point, label) }) {
                changed += 1
                run?.check("“" + DoubleTapLogic.preview(edit.find) + "”",
                           edit.replace.isEmpty ? tr("doubletap.run.removed") : edit.replace)
            }
            // The clipboard gets back what it held before the next paste takes it.
            if index < placed.count - 1 { try? await Task.sleep(nanoseconds: 800_000_000) }
        }
        showCursor?(nil, "")
        record?(request, "\(changed)/\(edits.count) changed in \(appName)")
        if changed == 0 {
            // The app would not let Nook select the text this way: the chat takes the task over with mouse and keyboard.
            if let fallback { return handOff(fallback) }
            report(.warning, tr("doubletap.edit.refused", appName))
        } else if changed < edits.count {
            report(.info, tr("doubletap.editedSome", changed, edits.count, appName), detail: tr("doubletap.typed.undo"))
        } else {
            report(.success, tr("doubletap.edited", appName), detail: tr("doubletap.typed.undo"))
        }
    }

    /// Changes the parts of the text being edited in the browser's tab in front, through the page agent: one call changes
    /// them all, last first, each found again when the user typed meanwhile. The editor's own undo takes them back.
    private func editInBrowser(request: String, focus: DoubleTapPageFocus, app: NSRunningApplication,
                               browser: BrowserExtensionClient,
                               fallback: (() -> Void)?) async {
        let appName = app.localizedName ?? ""
        let screen = await pageText(in: browser) ?? screenText(app.bundleIdentifier ?? "") ?? ""
        guard !Task.isCancelled else { return }
        step(tr("doubletap.step.thinking", DoubleTapLogic.preview(request)))
        let clipboard = clipboardText() ?? ""
        let facts = facts()
        let reply = await answer(DoubleTapLogic.editSystem, maxTokens: Self.longAnswer) { budget in
            DoubleTapLogic.editPrompt(request: request, app: appName, window: focus.title, document: focus.text,
                                      cursor: focus.selection, clipboard: clipboard, facts: facts, screen: screen,
                                      budget: budget)
        }
        guard !Task.isCancelled else { return }
        guard let reply else { return report(.warning, tr("doubletap.edit.failed")) }
        let (edits, missed) = DoubleTapLogic.edits(from: reply, in: focus.text)
        guard !edits.isEmpty else {
            if missed > 0 {
                if let fallback { return handOff(fallback) }
                return report(.info, tr("doubletap.edit.notFound"))
            }
            // Nothing there to change: new text at the cursor after all ("schrijf de inleiding"), else a task for the chat.
            guard DoubleTapLogic.asksToWrite(request) else { return noCursor(fallback) }
            return await write(request: request, at: Self.spot(focus, screen: screen), in: app, browser: browser)
        }
        step(tr("doubletap.step.editing", appName, DoubleTapLogic.editPreview(edits[edits.count - 1])))
        try? await Task.sleep(nanoseconds: Self.previewPause)
        guard !Task.isCancelled else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return report(.info, tr("doubletap.moved"))
        }
        let result = await BrowserExtensionService.shared.hub.call("replace", params: DoubleTapLogic.replaceParams(edits, in: focus),
                                                                  browser: browser.id, timeout: DoubleTapLogic.browserFillTimeout)
        if DoubleTapLogic.extensionRefused(result.error) { return report(.info, tr("doubletap.browser.off", appName)) }
        let changed = result.ok ? DoubleTapLogic.replaced(fromJSON: result.text).filter(edits.indices.contains) : []
        for index in changed {
            let edit = edits[index]
            run?.check("“" + DoubleTapLogic.preview(edit.find) + "”", edit.replace.isEmpty ? tr("doubletap.run.removed") : edit.replace)
        }
        record?(request, "\(changed.count)/\(edits.count) changed in \(appName) via the browser extension")
        if changed.isEmpty {
            // The page would not take it this way: the chat takes the task over with mouse and keyboard.
            if let fallback { return handOff(fallback) }
            report(.warning, tr("doubletap.edit.refused", appName))
        } else if changed.count < edits.count {
            report(.info, tr("doubletap.editedSome", changed.count, edits.count, appName), detail: tr("doubletap.typed.undo"))
        } else {
            report(.success, tr("doubletap.edited", appName), detail: tr("doubletap.typed.undo"))
        }
    }

    private func noCursor(_ fallback: (() -> Void)?) {
        if let fallback { handOff(fallback) } else { report(.info, tr("doubletap.noField")) }
    }

    /// "Fill this in" where there is no form to fill: write at the cursor when there is one, else say `otherwise`.
    private func writeInstead(request: String, app: NSRunningApplication, otherwise: String) async {
        guard let cursor = await Self.cursor(in: app) else { return report(.info, otherwise) }
        let asked = request.trimmingCharacters(in: .whitespacesAndNewlines)
        await write(request: asked.isEmpty ? "Fill this in for me." : asked,
                    at: Self.spot(cursor, screen: screenText(app.bundleIdentifier ?? "") ?? ""), in: app)
    }

    /// The text around the cursor, when the focus of the app in front is a text that takes typing: nil when it is not
    /// (the desktop, a list, a button) or when it is a password field. An app that keeps its text from the accessibility
    /// layer (some Electron apps) but has a text focus gives an empty snapshot: Nook writes without the context.
    private static func cursor(in app: NSRunningApplication) async -> AutocompleteFieldSnapshot? {
        let pid = app.processIdentifier
        let secure = await Task.detached(priority: .userInitiated, operation: { DoubleTapForm.focusIsSecure(pid: pid) }).value
        guard !secure else { return nil }
        let height = NSScreen.screens.first?.frame.height ?? 0
        let screens = NSScreen.screens.map(\.frame)
        if let snapshot = await Task.detached(operation: { AutocompleteField.read(screenHeight: height, screens: screens) }).value {
            return snapshot
        }
        guard FlowPaste.focusTakesText() == true else { return nil }
        return AutocompleteFieldSnapshot(before: "", after: "", hasSelection: false, caret: nil)
    }

    /// Writes what the brain answers at `spot`: through the page agent in a browser tab (`browser`), else with the
    /// clipboard and ⌘V, which is also the way when the page would not take the text.
    private func write(request: String, at spot: WriteSpot, in app: NSRunningApplication,
                       browser: BrowserExtensionClient? = nil) async {
        guard ask != nil else { return report(.warning, tr("doubletap.noBrain")) }
        let appName = app.localizedName ?? ""
        step(tr("doubletap.step.thinking", DoubleTapLogic.preview(request)))
        let facts = facts()
        let reply = await answer(DoubleTapLogic.writeSystem, maxTokens: Self.longAnswer) { budget in
            DoubleTapLogic.writePrompt(request: request, app: appName, window: spot.window, before: spot.before,
                                       after: spot.after, selected: spot.selected, facts: facts, screen: spot.screen,
                                       budget: budget)
        }
        guard !Task.isCancelled else { return }
        guard let reply else { return report(.warning, tr("doubletap.write.failed")) }
        guard let text = DoubleTapLogic.written(from: reply) else { return report(.info, tr("doubletap.write.nothing")) }

        // What Nook is about to type stays in the notch for a moment, so Stop can still keep it out.
        step(tr("doubletap.step.typing", appName, DoubleTapLogic.preview(text)))
        try? await Task.sleep(nanoseconds: Self.previewPause)
        guard !Task.isCancelled else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return report(.info, tr("doubletap.moved"))
        }
        if let browser, let page = spot.page {
            let result = await BrowserExtensionService.shared.hub.call("insert", params: DoubleTapLogic.insertParams(text, at: page),
                                                                      browser: browser.id, timeout: DoubleTapLogic.browserFillTimeout)
            if DoubleTapLogic.extensionRefused(result.error) { return report(.info, tr("doubletap.browser.off", appName)) }
            if result.ok {
                record?(request, "\(text.count) characters written in \(appName) via the browser extension")
                run?.check(tr("doubletap.run.typed"), text)
                return report(.success, tr("doubletap.typed", appName), detail: tr("doubletap.typed.undo"))
            }
            // The page would not take it this way (an editor of its own): the clipboard and ⌘V, as in any app.
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                return report(.info, tr("doubletap.moved"))
            }
        }
        switch FlowPaste.insert(text) {
        case .pasted:
            run?.check(tr("doubletap.run.typed"), text)
            report(.success, tr("doubletap.typed", appName), detail: tr("doubletap.typed.undo"))
        case .noAccess:
            report(.warning, tr("doubletap.noAccess"), action: NookToastAction(title: tr("doubletap.openSettings")) {
                SystemPermission.accessibility.openSettings()
            })
        case .noField:
            report(.warning, tr("doubletap.write.refused", appName))
        }
    }
}

/// What one double tap filled in, for the card that shows it.
struct DoubleTapOutcome {
    struct Submit {
        /// The button's own label ("Send", "Sign up").
        var label: String
        /// Presses it; false when the app or the button is gone.
        var perform: () -> Bool
    }

    var app: String
    var count: Int
    var filled: [(label: String, value: String)]
    var undo: (() -> Void)?
    var submit: Submit?
}

// MARK: - The form in front

/// The text fields of the focused window of one app, read through the accessibility layer, with the elements to write to.
/// Not on the main actor: reading walks up to `maxNodes` elements of another app, so callers run it off the main thread.
struct DoubleTapForm {
    struct Entry {
        var field: DoubleTapField
        var element: AXUIElement
    }

    struct Button {
        var label: String
        var element: AXUIElement
    }

    var title: String
    var fields: [Entry]
    var focusIsSecure: Bool
    /// The button that sends this form (`DoubleTapLogic.submitButton`), if there is one.
    var submit: Button?
    /// The window's text around its fields in reading order (`DoubleTapLogic.formText`).
    var pieces: [DoubleTapFormPiece] = []

    private static let maxNodes = 4_000
    private static let maxDepth = 40
    private static let maxFields = 80
    private static let maxButtons = 80
    private static let maxPieces = 1_500

    /// Chromium and Electron build their accessibility tree only for a client that asks.
    static func wake(_ app: NSRunningApplication) {
        AutocompleteField.wake(app)
    }

    /// Whether the cursor is in a password field of the app.
    static func focusIsSecure(pid: pid_t) -> Bool {
        let root = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(root, 1.0)
        guard let focused = element(root, kAXFocusedUIElementAttribute) else { return false }
        return string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole || string(focused, kAXRoleAttribute) == "AXSecureTextField"
    }

    /// Nil when the app shows no window or no field.
    static func read(pid: pid_t) -> DoubleTapForm? {
        let root = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(root, 1.0)
        let focused: AXUIElement? = element(root, kAXFocusedUIElementAttribute)
        let focusIsSecure = focused.map { (string($0, kAXSubroleAttribute) ?? "") == kAXSecureTextFieldSubrole } ?? false
        guard let window = element(root, kAXFocusedWindowAttribute) ?? focused.flatMap({ element($0, kAXWindowAttribute) }) else {
            return focusIsSecure ? DoubleTapForm(title: "", fields: [], focusIsSecure: true, submit: nil) : nil
        }
        var entries: [Entry] = []
        var buttons: [Button] = []
        var pieces: [DoubleTapFormPiece] = []
        var visited = 0
        collect(window, depth: 0, focused: focused, visited: &visited, into: &entries, buttons: &buttons, pieces: &pieces)
        guard !entries.isEmpty || focusIsSecure else { return nil }
        let defaultButton = element(window, kAXDefaultButtonAttribute)
        let defaultIndex = defaultButton.flatMap { target in buttons.firstIndex { CFEqual($0.element, target) } }
        let submit = DoubleTapLogic.submitButton(labels: buttons.map(\.label), defaultIndex: defaultIndex).map { buttons[$0] }
        return DoubleTapForm(title: string(window, kAXTitleAttribute) ?? "", fields: entries, focusIsSecure: focusIsSecure,
                             submit: submit, pieces: pieces)
    }

    private static func collect(_ node: AXUIElement, depth: Int, focused: AXUIElement?, visited: inout Int, into entries: inout [Entry],
                                buttons: inout [Button], pieces: inout [DoubleTapFormPiece]) {
        guard depth <= maxDepth, visited < maxNodes, entries.count < maxFields else { return }
        visited += 1
        let axRole = string(node, kAXRoleAttribute) ?? ""
        if axRole == kAXMenuBarRole { return }
        let subrole = string(node, kAXSubroleAttribute)
        let role = UIControl.role(axRole, subrole: subrole)
        if ["field", "textarea", "combobox", "search", "password"].contains(role) {
            let secure = role == "password" || subrole == kAXSecureTextFieldSubrole
            let enabled = bool(node, kAXEnabledAttribute) ?? true
            if enabled {
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
                let value = secure ? "" : (string(node, kAXValueAttribute) ?? "")
                let isFocused = focused.map { CFEqual($0, node) } ?? false
                pieces.append(.field(entries.count))
                entries.append(Entry(field: DoubleTapField(id: entries.count + 1, role: role, label: label(of: node), value: value,
                                                           focused: isFocused, secure: secure, settable: settable.boolValue,
                                                           source: entries.count),
                                     element: node))
            }
            return
        }
        if role == "button" {
            if bool(node, kAXEnabledAttribute) ?? true, buttons.count < maxButtons {
                let name = label(of: node)
                if !name.isEmpty { buttons.append(Button(label: String(name.prefix(80)), element: node)) }
            }
            return
        }
        // The text around the fields (a label, a question, an instruction) tells what a field without a label asks.
        if axRole == kAXStaticTextRole, pieces.count < maxPieces,
           let text = string(node, kAXValueAttribute), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pieces.append(.text(text))
            return
        }
        for child in children(node) {
            collect(child, depth: depth + 1, focused: focused, visited: &visited, into: &entries, buttons: &buttons, pieces: &pieces)
            if visited >= maxNodes || entries.count >= maxFields { return }
        }
    }

    /// The name a person sees for a field: its title, its description (aria-label), the text of its label, its placeholder.
    private static func label(of node: AXUIElement) -> String {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = string(node, name), !text.trimmingCharacters(in: .whitespaces).isEmpty {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let titled = element(node, kAXTitleUIElementAttribute),
           let text = string(titled, kAXValueAttribute) ?? string(titled, kAXTitleAttribute),
           !text.trimmingCharacters(in: .whitespaces).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for name in ["AXPlaceholderValue", kAXHelpAttribute] {
            if let text = string(node, name), !text.trimmingCharacters(in: .whitespaces).isEmpty {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    /// Writes a value and reads it back: true only when the field now holds it.
    static func write(_ value: String, to entry: Entry) -> Bool {
        guard !entry.field.secure else { return false }
        let status = AXUIElementSetAttributeValue(entry.element, kAXValueAttribute as CFString, value as CFString)
        guard status == .success else { return false }
        let now = string(entry.element, kAXValueAttribute) ?? ""
        return now.trimmingCharacters(in: .whitespacesAndNewlines) == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Accessibility values

    private static func copy(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = copy(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func string(_ node: AXUIElement, _ name: String) -> String? {
        copy(node, name) as? String
    }

    private static func bool(_ node: AXUIElement, _ name: String) -> Bool? {
        copy(node, name) as? Bool
    }

    private static func children(_ node: AXUIElement) -> [AXUIElement] {
        guard let value = copy(node, kAXChildrenAttribute), CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let children = (value as? [AXUIElement]) ?? []
        // A child does not take the root's timeout: one hung element would otherwise wait the global default.
        for child in children { AXUIElementSetMessagingTimeout(child, 1.0) }
        return children
    }
}

// MARK: - What is in front, for the suggestions

extension DoubleTapLogic {
    /// The dominant language of a selection ("nl", "en"), when there is enough text to tell.
    static func language(of text: String) -> String? {
        let words = text.split { $0.isWhitespace || $0.isNewline }
        guard words.count >= 3 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(2_000)))
        guard let language = recognizer.dominantLanguage,
              (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) >= 0.5 else { return nil }
        return language.rawValue
    }
}

extension DoubleTapScene {
    /// The focused text of app `pid`, read through the accessibility layer of that app (not the system-wide focus, which
    /// moves to Nook's field as soon as it opens). A password field counts as no text at all: it is never read.
    /// Not on the main actor: it asks another app, which may take a moment.
    static func readFocus(pid: pid_t) -> DoubleTapScene {
        var scene = DoubleTapScene()
        guard AXIsProcessTrusted() else { return scene }
        let root = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(root, 0.5)
        guard let focused = element(root, kAXFocusedUIElementAttribute) else { return scene }
        let role = string(focused, kAXRoleAttribute) ?? ""
        let subrole = string(focused, kAXSubroleAttribute) ?? ""
        guard role != "AXSecureTextField", subrole != kAXSecureTextFieldSubrole else { return scene }
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &settable)
        let editableAncestor = element(focused, "AXEditableAncestor") != nil
        switch role {
        case "AXTextArea":
            scene.focus = .text
        case "AXWebArea" where editableAncestor:
            scene.focus = .text
        case "AXTextField", "AXComboBox", "AXSearchField":
            scene.focus = .field
        default:
            // Rich web editors (a mail body, a chat box in a browser): an editable group.
            scene.focus = editableAncestor || settable.boolValue ? .text : .none
        }
        guard scene.focus != .none else { return scene }
        let value = string(focused, kAXValueAttribute) ?? ""
        let count = (copy(focused, kAXNumberOfCharactersAttribute) as? Int) ?? value.count
        scene.focusEmpty = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && count <= 1
        scene.selection = String((string(focused, kAXSelectedTextAttribute) ?? "").prefix(4_000))
        scene.placeholder = string(focused, kAXPlaceholderValueAttribute) ?? ""
        return scene
    }

    private static func copy(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = copy(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func string(_ node: AXUIElement, _ name: String) -> String? {
        copy(node, name) as? String
    }
}
