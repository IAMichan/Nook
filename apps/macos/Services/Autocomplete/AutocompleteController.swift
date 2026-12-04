import AppKit
import Carbon.HIToolbox
import Combine

/// Autocomplete anywhere: while you type in any app, a model on this Mac suggests how the sentence goes on, as grey text at
/// the cursor. Tab takes the next word, ⇧Tab all of it; typing what was suggested keeps the rest; any other key sends it
/// away. Also: emoji by name (`:lachen`) or for an emoticon (`:-)`), a fix for the word you just mistyped, and other words for
/// a selected word. In terminals only in a coding agent's prompt (see `CompletionTerminal`).
///
/// The text before the cursor is read through the Accessibility API, given to the model on this Mac and forgotten again.
/// Password fields are never read, and nothing runs while macOS Secure Input is on. The model is a GGUF file: by default the
/// one already on this Mac, one Nook downloads itself, or the model Nook's brain downloaded (MLX).
///
/// The flow: key watcher → short pause → read the field → proposal → overlay. Nook adds what it knows: your memory and the
/// text on screen.
@MainActor
final class AutocompleteController: ObservableObject {
    static let shared = AutocompleteController()

    enum State: Equatable {
        case off, noAccess, noModel, loading, ready
        case failed(String)
    }

    @Published private(set) var state: State = .off
    /// GGUF models found on this Mac and Nook's own, newest first.
    @Published private(set) var candidates: [CompletionModelFile] = []
    @Published private(set) var activeModel: CompletionSource?
    /// The lighter model this Mac has for the battery (see `CompletionPower.lighterModel`), whether or not it runs now.
    @Published private(set) var lighterModel: CompletionModelFile?
    /// The brain's installed models (MLX), which autocomplete can use too.
    @Published private(set) var brainModels: [(id: String, title: String)] = []
    @Published private(set) var trusted = AXIsProcessTrusted()
    /// Apps typed in since launch (bundle id → name), for the per-app settings.
    @Published private(set) var seenApps: [String: String] = [:]
    @Published private(set) var lastSite: String?

    /// What Nook's memory knows about the user that matters for what is on screen and being written (set by AppModel).
    var facts: (_ context: String) -> [String] = { _ in [] }
    /// The text Nook already read in the front window of this app (set by AppModel).
    /// Whether autocomplete may look at the window (Nook's screen reading is on); otherwise it reads it through Accessibility.
    var readsScreen: () -> Bool = { false }

    private struct Completion {
        var suggestion: CompletionSuggestion
        /// The text before the cursor this suggestion continues; grows as words are taken or typed through.
        var anchor: String
        /// Until its first word is taken (for the statistics).
        var fresh = true
        /// The field and app it was made for, to write the next suggestion ahead (see `upcoming`).
        var snapshot: AutocompleteFieldSnapshot
        var app: NSRunningApplication
        var after: String
        var maxWords: Int
        /// From the user's own phrases (see `CompletionPhrases`), not the model: Escape makes it count less.
        var learned = false
        /// Shown in a card under the cursor rather than as ghost text in the line.
        var inCard = false
    }

    /// The suggestion after the one on screen, written while that one is on screen (see `writeAhead`).
    private struct Upcoming {
        var app: String?
        var before: String
        var task: Task<CompletionResult?, Never>
        /// Set once the model is done: taking the last word then shows it at once.
        var done = false
        var result: CompletionResult?
    }

    private enum Proposal {
        case completion(Completion)
        /// Replace the last `delete` characters with `insert` (typo fix of `word`, or the emoji for the emoticon `word`).
        case replacement(delete: Int, insert: String, word: String)
        /// The emoji picker after a colon: the arrow keys move through `choices`, Tab or Return takes the selected one.
        case emoji(EmojiPicker)
    }

    private struct EmojiPicker {
        var query: String
        var choices: [CompletionEmoji]
        var selected = 0
        var anchor: CGRect
        /// The text before the colon: emoji that fit it come first.
        var context: String
    }

    /// Emoji per row in the picker: 1 to 9 pick from the row with the selection.
    private static let emojiColumns = CompletionKeyGate.emojiColumns

    private let store = AutocompleteStore.shared
    private let overlay = GhostOverlay()
    private let builder = PromptBuilder()
    /// Accessibility answers can take tens of milliseconds: reading happens here, not on the main thread.
    private let readQueue = DispatchQueue(label: "nl.imdigital.nook.autocomplete.read", qos: .userInteractive)
    /// Goes up with everything the user does; results of older reads are dropped.
    private var readToken = 0

    /// What is on screen. A change to this or to the other state the hot keys follow (see `tapGate`) registers them at once.
    private var proposal: Proposal? { didSet { publishTapState() } }
    /// The model request for the text in the field now (`token` is `readToken` when it started).
    private var asking: (token: Int, done: Bool, eager: Bool)?
    /// How the text goes on once the suggestion on screen is taken, written while it is on screen: taking the last word then
    /// shows the next suggestion at once, without waiting for the model.
    private var upcoming: Upcoming?
    /// The focused field as last read, to tell its text after the next key before reading it again (see `speculate`).
    private var lastRead: (pid: pid_t, snapshot: AutocompleteFieldSnapshot)?
    /// The text before the cursor before and after the key the next read is for, when the key said what it would be: a read
    /// that still shows `old` came before the app took in the key and is read again.
    private var expected: (old: String, new: String)?
    /// Where the app last said the cursor was, in which field, behind which text: for a read where it says nothing (see
    /// `placed`).
    private var lastCaret: (field: String, frame: CGRect?, before: String, caret: CGRect, fontName: String?, fontSize: CGFloat?,
                            textColor: CompletionTextColor?)?
    /// What Nook typed last, behind which text, in which app: to check the app took all of it in (see `repairDroppedCharacters`).
    private var lastTyped: (app: String?, base: String, text: String)?
    /// Apps that take only the first character of each key event Nook sends: typed into one character at a time. Remembered
    /// across launches.
    private var oneByOneApps = Set(UserDefaults.standard.stringArray(forKey: AutocompleteController.oneByOneKey) ?? [])
    private static let oneByOneKey = "autocomplete.typeOneByOne"
    /// Suggestions made in the field being written in (see `CompletionMemo`).
    private var memo = CompletionMemo()
    /// The read to do again once the app has taken in a key (see `readAgain`).
    private var reread: (serial: Int, run: () -> Void)?
    private var rereadSerial = 0
    private lazy var fieldObserver = AutocompleteFieldObserver { [weak self] change in self?.fieldChanged(change) }
    /// The context around the typed text, per field (see `prompt(for:in:)`).
    private var fieldContext: (key: String, made: Date, context: CompletionContext)?
    /// The text around the field being written in (see `readWindow`), per field (same key as `fieldContext`). `stale`: the
    /// window may show something else by now; the text stays in the prompt until the new read is done.
    private var windowText: (key: String, text: String?, read: Date, stale: Bool, picture: Bool)?
    /// A read of the window is under way, and whether something happened since that asks for another.
    private var windowReading = false
    private var windowReadAgain = false
    /// The field the context was last made for: to read its window again after a click, without a read of the field.
    private var contextField: (key: String, app: NSRunningApplication, snapshot: AutocompleteFieldSnapshot)?
    private var windowWork: DispatchWorkItem?
    /// How long the field's text was at the last prompt (same key as `fieldContext`): much shorter means a message was sent.
    private var fieldLength: (key: String, length: Int)?
    /// The clipboard's change count and when Nook first saw it: only something copied in the last minutes says anything
    /// about what is being written.
    private var clipboardSeen: (count: Int, date: Date)?
    private let windowQueue = DispatchQueue(label: "nl.imdigital.nook.autocomplete.window", qos: .utility)
    private var alternatives: [String]? { didSet { publishTapState() } }
    private var refreshWork: DispatchWorkItem?
    private var warmWork: DispatchWorkItem?
    private var selectionWork: DispatchWorkItem?
    /// The field being written in, to learn from once the user leaves it or sends the message (see `record`).
    private struct PendingSample {
        var app: String
        /// The field's text when it was first seen: what was there before the user typed.
        var start: String
        var text: String
        /// The context the prompt was made with (the conversation, the page), for `CompletionSamples.Sample.context`.
        var context: CompletionContext?
        /// A lot of text came in at once (a paste, a template): not the user's own writing.
        var pasted = false
    }
    private var pendingSample: PendingSample?
    /// A suggestion was taken in the field `pendingSample` comes from: its whole text is learned from. Without one, only
    /// what was typed there, and only with `learnWithoutSuggestion`.
    private var sampleTaken = false
    /// More characters than this arriving between two keys is a paste, not typing.
    private static let pasteJump = 40
    /// The phrases the user writes again and again, from their writing samples (see `applyPersonalization`).
    private var phrases = CompletionPhrases()
    /// The most frequent of them, for the prompt.
    private var frequentPhrases: [String] = []
    /// Words (lowercased) the typo check leaves alone: the user's own vocabulary, and fixes turned down with Escape.
    private var knownWords: Set<String> = [] { didSet { typoVocabulary = nil } }
    private var ignoredTypos: Set<String> = [] { didSet { typoVocabulary = nil } }
    /// `knownWords` and `ignoredTypos` together for the typo check: built again only when one of them changed, not on
    /// every keystroke (the vocabulary can hold tens of thousands of words).
    private var typoVocabulary: Set<String>?
    /// British or American, as the user's earlier writing shows (see `CompletionSpelling`); the field's own text goes first.
    private var writingHabit = CompletionSpelling.Habit()
    private var typoKnown: Set<String> {
        if let typoVocabulary { return typoVocabulary }
        let union = knownWords.union(ignoredTypos)
        typoVocabulary = union
        return union
    }

    /// The app whose focused field the `suggestNow` key turned suggestions on in, where they are off (the app, the site or a
    /// small field): like Cotypist's force-activate, it stays on for that field until the focus moves to another field or app.
    private var forcedApp: pid_t? { didSet { publishTapState() } }

    private var keyTap: AutocompleteKeyTap?
    private var hotKeys: AutocompleteHotKeys?
    /// Key window changes (whether keys typed in Nook are its own) and settings or pauses, for the key tap's state.
    private var tapStateObservers: [NSObjectProtocol] = []
    private var storeObserver: AnyCancellable?
    /// The battery, Low Power Mode, heat and the battery settings, as `power`.
    private var powerObserver: AnyCancellable?
    /// The plan the controller last acted on (see `powerChanged`).
    private var appliedPower = CompletionPower.full
    private var appObserver: NSObjectProtocol?
    private var wakeObservers: [NSObjectProtocol] = []
    private var trustTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?

    private var completer: (any CompletionEngine)?
    /// The LoRA adapter the loaded GGUF model runs with (see `CompletionPreferences.loraAdapterPath`).
    private var loadedAdapter = ""
    private var loading: (identity: String, task: Task<(any CompletionEngine)?, Never>)?

    /// How often to re-read the field while the app takes in a key, and how many times. An app that reports its changes (see
    /// `AutocompleteFieldObserver`) is read again at once, without waiting for the interval.
    private let settleInterval: TimeInterval = 0.03
    private let settleAttempts = 12
    /// The same after a key whose text was predicted (see `expected`): shorter, since the model is already writing. A read
    /// that shows neither the text before the key nor the predicted text is read again only a few times.
    private let expectInterval: TimeInterval = 0.01
    private let expectAttempts = 15
    private let unexpectedAttempts = 4
    /// The context around a field is gathered again after this long (and after a message is sent).
    private static let contextSeconds: TimeInterval = 180
    /// A window read from the picture is looked at again this long after the last time, for messages that came in. It costs
    /// one recognition, and the model reads nothing new when the text is the same.
    private static let pictureSeconds: TimeInterval = 30
    /// How long after a click or a new focus the window is read: a chat app has drawn the conversation by then.
    private static let clickReadDelay: TimeInterval = 0.4
    /// The clipboard goes into the prompt only this long after it was copied.
    private static let clipboardSeconds: TimeInterval = 5 * 60
    /// The model leaves memory after this long without a suggestion: a model of several GB held for a quarter of an hour
    /// after the last key slowed down the rest of the Mac.
    private static let idleSeconds: UInt64 = 5 * 60
    /// At launch the model loads only after this long, not in the middle of everything else that starts then. A key
    /// before that still loads it at once.
    private static let launchDelay: UInt64 = 45
    /// Set on the first `refresh`, which is at launch.
    private static let launched = Date()

    private var prefs: CompletionPreferences { store.prefs }

    private init() {}

    // MARK: Starting

    /// At launch, and whenever autocomplete is turned on or off or its model changes.
    /// A model file was just deleted or moved to the Trash: drop it from the list at once, then look again (scanning the model
    /// folders on this Mac takes a moment).
    func forget(_ url: URL) {
        candidates.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
        refresh()
    }

    func refresh() {
        trustTask?.cancel()
        trustTask = nil
        trusted = AXIsProcessTrusted()
        guard prefs.enabled else {
            stop()
            state = .off
            return
        }
        if phrases.isEmpty { applyPersonalization() }
        Task {
            let folder = AutocompleteStore.modelsFolder
            let found = await Task.detached(priority: .utility) {
                CompletionModelLocator.foundModels() + CompletionModelLocator.nookModels(in: folder)
            }.value
            // A scan that started before a file was deleted still lists it.
            candidates = found.filter { FileManager.default.fileExists(atPath: $0.url.path) }
            brainModels = EmbeddedModel.shared.autocompleteModels
            let preferred = AppSettings.shared.localModel
            let usual = CompletionSource.resolve(stored: prefs.modelPath, files: found, brainModels: brainModels, preferredBrain: preferred)
            if case .gguf(let file) = usual { lighterModel = CompletionModelLocator.lighter(than: file, candidates: found) } else { lighterModel = nil }
            let model = power.lighterModel ? lighterModel.map(CompletionSource.gguf) ?? usual : usual
            if model?.identity != activeModel?.identity || (completer != nil && loadedAdapter != adapterIdentity(for: model)) { unload() }
            activeModel = model
            guard prefs.enabled else { return }
            guard trusted, start() else {
                state = .noAccess
                waitForTrust()
                return
            }
            guard let model else { state = .noModel; return }
            state = .ready
            // Load it now, so the first suggestion does not wait; at launch after `launchDelay`.
            let wait = Double(Self.launchDelay) - Date().timeIntervalSince(Self.launched)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard prefs.enabled, activeModel?.identity == model.identity else { return }
            // Paused on battery: no model in memory for suggestions that do not come; the first key on the charger loads it.
            guard !power.paused else { return }
            if completer == nil, await loadedCompleter(for: model) != nil { scheduleUnload() }
            if case .brain(let id, _) = model { EmbeddedModel.shared.preloadForAutocomplete(id) }
        }
    }

    func askForAccessibility() {
        trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !trusted { waitForTrust() }
    }

    /// The "Allow" button. Asking macOS first is what puts Nook in the list in System Settings; opening the pane alone shows a
    /// list without Nook in it. With Accessibility granted and still no key tap, the missing one is Input Monitoring.
    func openAccessibilitySettings() {
        if AXIsProcessTrusted() {
            if !CGRequestListenEventAccess() { SystemPermission.inputMonitoring.openSettings() }
        } else {
            trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            if !trusted { SystemPermission.accessibility.openSettings() }
        }
        PermissionMonitor.shared.refresh()
        if prefs.enabled { waitForTrust() }
    }

    /// Writes the last field's text as a sample (at quit).
    func flush() { commitSample() }

    /// Until macOS trusts Nook there is no key tap: check every 2 s and start once it does.
    private func waitForTrust() {
        trustTask?.cancel()
        trustTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.prefs.enabled else { return }
                if AXIsProcessTrusted() { self.refresh(); return }
            }
        }
    }

    /// As Cotypist: a key tap that only listens (see `AutocompleteKeyTap`), and the keys autocomplete takes as hot keys
    /// registered from `tapGate` (see `AutocompleteHotKeys`). No key the user types ever waits for Nook.
    private func start() -> Bool {
        guard keyTap == nil else { return true }
        let newTap = AutocompleteKeyTap { [weak self] event in
            MainActor.assumeIsolated { self?.tapped(event) }
        }
        guard newTap.start() else { return false }
        keyTap = newTap
        hotKeys = AutocompleteHotKeys { [weak self] press, flags in
            self?.hotKeyPressed(Key(code: press.code, flags: flags, characters: press.characters))
        }
        publishTapState()
        let center = NotificationCenter.default
        tapStateObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.publishTapState() }
            }
        }
        // Fires before the change: publish once it is made.
        storeObserver = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.publishTapState() } }
        }
        // Plugged in or out, Low Power Mode, a battery setting: on to the plan at once, and to the lighter model or back.
        appliedPower = power
        powerObserver = EnergyMonitor.shared.$signals.combineLatest(store.$prefs)
            .map { CompletionPower.plan(prefs: $1, signals: $0) }
            .removeDuplicates()
            .sink { [weak self] next in
                // Published before the change is made: act once it is.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.powerChanged(to: next) } }
            }

        appObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appChanged(app) }
        }
        // After sleep the GPU has let the model's buffers go: read the field's prompt in again before the first key.
        let workspace = NSWorkspace.shared.notificationCenter
        wakeObservers = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleWarm(after: 1) }
            }
        }
        MemoryPressure.shared.register("autocomplete") { [weak self] _ in MainActor.assumeIsolated { self?.unload() } }
        if let app = frontApp { readQueue.async { AutocompleteField.wake(app) } }
        fieldObserver.watch(frontApp?.processIdentifier)
        // What is on the clipboard now was copied before autocomplete started: not recent.
        clipboardSeen = (NSPasteboard.general.changeCount, .distantPast)
        return true
    }

    private func powerChanged(to next: CompletionPower) {
        let previous = appliedPower
        guard next != previous else { return }
        appliedPower = next
        if next.paused || (next.onDemand && !previous.onDemand) { dismiss() }
        publishTapState()
        if next.lighterModel != previous.lighterModel, lighterModel != nil { refresh() }
    }

    private func stop() {
        dismiss()
        commitSample()
        keyTap?.stop()
        hotKeys?.stop()
        hotKeys = nil
        tapStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        tapStateObservers = []
        storeObserver = nil
        powerObserver = nil
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        wakeObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        wakeObservers = []
        MemoryPressure.shared.unregister("autocomplete")
        fieldObserver.stop()
        keyTap = nil
        appObserver = nil
        unload()
    }

    private func appChanged(_ app: NSRunningApplication?) {
        let own = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        if let app, !own { readQueue.async { AutocompleteField.wake(app) } }
        // Nook's own fields are read through AppKit (see `AutocompleteField.readOwn`), not watched through accessibility.
        fieldObserver.watch(own ? nil : app?.processIdentifier)
        store.offUntilSwitch = nil
        forcedApp = nil
        if lastSite != nil { lastSite = nil }
        fieldContext = nil
        windowText = nil
        contextField = nil
        windowWork?.cancel()
        upcoming = nil
        lastRead = nil
        memo.forget()
        commitSample()
        dismiss()
        scheduleWarm(after: 0.3)
    }

    // MARK: State

    /// The app the keys go to. A Nook panel can take keys without making Nook the front app (the notch): then it is Nook.
    private var frontApp: NSRunningApplication? {
        NSApp.keyWindow != nil ? NSRunningApplication.current : NSWorkspace.shared.frontmostApplication
    }
    private var ownAppInFront: Bool { frontApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier }

    /// A key recorder in Settings is waiting for keys: they are all its own, none goes to autocomplete.
    var recordingKeys = 0 { didSet { publishTapState() } }

    /// In Nook itself, only while a text view to write in has the focus (see `AutocompleteField.ownTextView`): every other key
    /// (a shortcut, a key recorder) stays Nook's.
    private var ownFieldFocused: Bool { recordingKeys == 0 && standAsideReasons.isEmpty && AutocompleteField.ownTextView() != nil }

    /// Why autocomplete leaves Nook's focused field alone: a composer suggests in it itself (`ComposerCompleter`), or shows
    /// grey text of its own there (`ComposerInlineGhost`). Then no suggestion of autocomplete's beside it, and Tab and Escape
    /// stay with the composer.
    private var standAsideReasons = Set<String>()

    func standAside(_ on: Bool, for reason: String = "ghost") {
        let before = standAsideReasons.isEmpty
        if on { standAsideReasons.insert(reason) } else { standAsideReasons.remove(reason) }
        guard before != standAsideReasons.isEmpty else { return }
        // Off again: the next key asks for a suggestion as usual.
        if on { dismiss() }
        publishTapState()
    }

    /// Whether autocomplete itself suggests in Nook's own fields right now: on, allowed and with a model, not paused. A
    /// composer that writes with autocomplete's model then leaves the rest of the sentence to it (`ComposerCompleter.handsOver`),
    /// so it gets everything that makes autocomplete fast (suggestions remembered and written ahead, the first words at once,
    /// the prompt read in before the first letter) and the two never wait on each other's model.
    var suggestsInOwnFields: Bool {
        guard prefs.enabled, activeModel != nil, !power.paused else { return false }
        guard state == .ready || state == .loading else { return false }
        let bundleID = Bundle.main.bundleIdentifier
        return (prefs.isEnabled(inApp: bundleID) || prefs.onlyAgentPrompts(inApp: bundleID)) && !store.isPaused(app: bundleID)
    }

    /// What the battery allows right now. The signals are read by `EnergyMonitor` for the whole app, so this is a cached
    /// value and not a trip to IOKit per keystroke.
    private var power: CompletionPower { CompletionPower.plan(prefs: prefs, signals: EnergyMonitor.shared.signals) }

    private func isActive(in app: NSRunningApplication?) -> Bool {
        guard let app, !IsSecureEventInputEnabled(), activeModel != nil else { return false }
        let bundleID = app.bundleIdentifier
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            guard ownFieldFocused else { return false }
        } else if let bundleID, ScreenReader.excludedBundles.contains(bundleID) {
            // An app Nook never reads (a password manager, or one picked in Settings › Privacy) gets no suggestions either.
            return false
        }
        if forcedApp == app.processIdentifier { return !power.paused }
        let enabled = prefs.isEnabled(inApp: bundleID) || prefs.onlyAgentPrompts(inApp: bundleID)
        return enabled && !store.isPaused(app: bundleID) && !power.paused
    }

    /// Whether the `suggestNow` key can turn suggestions on in the focused field of `app`, where they are off: never in a
    /// password manager, an app Nook does not read, under Secure Input, or with nothing to suggest with.
    private func canForce(in app: NSRunningApplication?) -> Bool {
        guard let app, prefs.enabled, prefs.suggestNow != nil, !IsSecureEventInputEnabled(), activeModel != nil, !power.paused else { return false }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return ownFieldFocused }
        if let bundleID = app.bundleIdentifier, ScreenReader.excludedBundles.contains(bundleID) { return false }
        return !CompletionPreferences.passwordManagers.contains(app.bundleIdentifier ?? "")
    }

    var isPausedEverywhere: Bool { store.isPaused(app: nil) }

    /// Turned on but not working: no access, no model, or the model failed. Shown in the notch and as a badge in Settings.
    var needsAttention: Bool {
        guard prefs.enabled else { return false }
        switch state {
        case .noAccess, .noModel, .failed: return true
        default: return false
        }
    }

    func togglePauseEverywhere() {
        if store.isPaused(app: nil) { store.resume() } else { store.pause(minutes: nil); dismiss() }
    }

    func togglePause(app bundleID: String) {
        if store.isPaused(app: bundleID) { store.resume(app: bundleID) }
        else { store.pause(app: bundleID, seconds: Double(prefs.pauseMinutes * 60)); dismiss() }
    }

    // MARK: Input

    private struct Key {
        var code: Int
        var flags: CGEventFlags
        var characters: String

        var modifiers: Int { AutocompleteKeyTap.modifiers(flags) }
        var press: CompletionKeyPress { CompletionKeyPress(code: code, modifiers: modifiers, characters: characters) }

        func matches(_ shortcut: CompletionShortcut?) -> Bool { press.matches(shortcut) }
    }

    /// The state `handle(_:)` decides by, for the hot keys to register (`CompletionKeyGate.hotKeys`). Applied with every
    /// change (see `publishTapState`).
    private func tapGate() -> CompletionKeyGate {
        let app = frontApp
        let bundleID = app?.bundleIdentifier
        var gate = CompletionKeyGate()
        gate.keysStayWithNook = ownAppInFront && !ownFieldFocused
        gate.active = isActive(in: app)
        gate.appKnown = bundleID != nil
        gate.leaveTab = prefs.app(bundleID).leaveTab
        gate.acceptWord = prefs.acceptWord
        gate.acceptAll = prefs.acceptAll
        gate.toggleAll = prefs.toggleAll
        gate.toggleApp = prefs.toggleApp
        gate.alternatives = prefs.wordAlternatives ? prefs.alternatives : nil
        gate.suggestNow = prefs.suggestNow
        gate.canForce = !gate.active && canForce(in: app)
        if let alternatives {
            gate.showing = .alternatives(count: alternatives.count)
        } else {
            switch proposal {
            case nil: gate.showing = .nothing
            case .completion: gate.showing = .completion
            case .replacement: gate.showing = .replacement
            case .emoji(let picker): gate.showing = .emoji(nameLength: picker.query.count, cells: overlay.emojiCells())
            }
        }
        return gate
    }

    private func publishTapState() {
        hotKeys?.set(tapGate().hotKeys())
    }

    /// A key or click the key tap saw, on the main thread. It is in the app already: the tap only listens.
    private func tapped(_ event: AutocompleteKeyTap.Event) {
        switch event {
        case .key(let press, let flags):
            // A key a hot key took comes in there (`hotKeyPressed`), should the tap see it as well.
            if hotKeys?.keys.contains(CompletionKeyGate.HotKey(code: press.code, modifiers: press.modifiers)) == true { return }
            let key = Key(code: press.code, flags: flags, characters: press.characters)
            if tapGate().swallows(key.press) {
                // Something here was waiting for this key, but no hot key held it (it showed in the same moment, or macOS
                // refused the key as a hot key): it is in the app, too late to take it.
                dismiss()
                if let app = frontApp, isActive(in: app) { scheduleRefresh() }
            } else {
                _ = handle(key)
            }
        case .mouseDown(let location):
            // The picker takes its own clicks (it is a panel that takes the mouse while it shows); the tap sees them too.
            if let emoji = tapGate().emojiCell(at: location), case .emoji(let picker) = proposal, picker.choices.indices.contains(emoji) {
                take(emoji, from: picker)
                return
            }
            // The click may move the cursor: the text before it is no longer known.
            lastRead = nil
            dismiss()
        case .mouseUp:
            scheduleSelectionCheck()
            // Perhaps another field: read its context into the model before the first key.
            scheduleWarm(after: 0.3)
            // Perhaps another conversation in the same window: nothing about the field says so.
            scheduleWindowRead(after: Self.clickReadDelay)
            // A click in Nook may have moved the focus to or from one of its text views.
            if ownAppInFront { DispatchQueue.main.async { MainActor.assumeIsolated { self.publishTapState() } } }
        }
    }

    /// A key a hot key kept from the app. When it is not autocomplete's after all (the state changed on the way, a number key
    /// that types no number on this layout), it goes on to the app as pressed, and on as typed here too.
    private func hotKeyPressed(_ key: Key) {
        if tapGate().swallows(key.press) {
            if !handle(key) { hotKeys?.pass(key.press, flags: key.flags) }
            return
        }
        hotKeys?.pass(key.press, flags: key.flags)
        _ = handle(key)
    }

    private func handle(_ key: Key) -> Bool {
        // In Nook only while writing in one of its text views: the shortcut recorders in Settings must see every key.
        if ownAppInFront, !ownFieldFocused { dismiss(); return false }
        let app = frontApp
        let bundleID = app?.bundleIdentifier

        if key.matches(prefs.toggleAll) { togglePauseEverywhere(); return true }
        if key.matches(prefs.toggleApp), let bundleID { togglePause(app: bundleID); return true }
        if prefs.wordAlternatives, key.matches(prefs.alternatives) { showAlternatives(); return true }
        // Asked for where suggestions are off: on for this field from now on (see `forcedApp`).
        if key.matches(prefs.suggestNow), !isActive(in: app), canForce(in: app), let app {
            forcedApp = app.processIdentifier
            dismiss()
            refreshProposal(eager: true)
            return true
        }

        guard isActive(in: app) else { dismiss(); return false }
        // Asked for: a suggestion for the text as it is, with the lower bar of a request.
        if key.matches(prefs.suggestNow) {
            dismiss()
            refreshProposal(eager: true)
            return true
        }
        if let bundleID, seenApps[bundleID] == nil { seenApps[bundleID] = app?.localizedName ?? bundleID }

        let commandLike = !key.flags.intersection([.maskCommand, .maskControl]).isEmpty
        let plainEscape = key.code == kVK_Escape && key.modifiers == 0

        if let alternatives {
            if !commandLike, let number = Int(key.characters), (1...alternatives.count).contains(number) {
                let choice = alternatives[number - 1]
                dismiss()
                typeText(choice)
                scheduleRefresh()
                return true
            }
            dismiss()
            if plainEscape { return true }
        }

        if let proposal {
            let tabLeftToApp = prefs.app(bundleID).leaveTab && key.code == kVK_Tab
            let acceptWord = key.matches(prefs.acceptWord) && !tabLeftToApp
            let acceptAll = key.matches(prefs.acceptAll) && !tabLeftToApp
            switch proposal {
            case .completion(var completion):
                if acceptWord || acceptAll {
                    let options = CompletionSuggestion.AcceptOptions(trailingSpace: prefs.trailingSpace, attachedPunctuation: prefs.punctuationWithWord)
                    let text = acceptAll ? completion.suggestion.acceptAll() : completion.suggestion.acceptNextChunk(options)
                    accept(text, leaving: completion)
                    return true
                }
                // Typing exactly what was suggested keeps the suggestion.
                if !commandLike, completion.suggestion.consume(typed: key.characters) {
                    completion.anchor += key.characters
                    if completion.suggestion.isEmpty {
                        // Typed to its end: the next suggestion follows as if it was taken.
                        self.proposal = nil
                        overlay.hide()
                        followUp(after: completion.anchor)
                        return false
                    }
                    self.proposal = .completion(completion)
                    // Move the ghost past the new letter right away; settle() puts it exactly where the app drew it.
                    overlay.advance(over: key.characters, remaining: completion.suggestion.remaining)
                    settle()
                    return false
                }
            case .replacement(let delete, let insert, let word):
                if acceptWord || acceptAll {
                    dismiss()
                    AutocompleteTyper.replace(last: delete, with: insert, mode: insertMode(bundleID))
                    store.recordAccepted(insert, first: true, app: bundleID)
                    scheduleRefresh()
                    return true
                }
                // Escape: the word is meant this way. Not offered again (it would come back with every letter of the next word).
                if plainEscape { ignoredTypos.insert(word.lowercased()) }
            case .emoji(var picker):
                if plainEscape { dismiss(); return true }
                if key.modifiers == 0, let step = emojiStep(key.code) {
                    picker.selected = min(max(picker.selected + step, 0), picker.choices.count - 1)
                    self.proposal = .emoji(picker)
                    showEmojiPicker(picker)
                    return true
                }
                // Return too, once a name is typed: ":D" and Return still sends the message.
                if acceptWord || acceptAll || (key.code == kVK_Return && key.modifiers == 0 && picker.query.count >= 2) {
                    take(picker.selected, from: picker)
                    return true
                }
                // 1 to 9: the emoji with that number in the row with the selection. Shift is allowed: some layouts need it for digits.
                if !commandLike, !key.flags.contains(.maskAlternate), let number = Int(key.characters), (1...Self.emojiColumns).contains(number) {
                    let index = picker.selected / Self.emojiColumns * Self.emojiColumns + number - 1
                    if picker.choices.indices.contains(index) { take(index, from: picker) }
                    return true
                }
                // Typing on in the name, or taking a letter back: filter right away, without reading the field again.
                if !commandLike, let query = emojiQuery(picker.query, after: key) {
                    readToken += 1
                    refreshWork?.cancel()
                    let choices = emojiChoices(for: query, context: picker.context)
                    if choices.isEmpty {
                        dismiss()
                    } else {
                        picker.query = query
                        picker.choices = choices
                        picker.selected = 0
                        self.proposal = .emoji(picker)
                        showEmojiPicker(picker)
                    }
                    return false
                }
            }
            // A learned phrase sent away before any of it was taken or typed: it counts less from now on.
            if plainEscape, case .completion(let completion) = proposal, completion.learned, completion.anchor == completion.snapshot.before,
               let key = CompletionPhrases.rejectionKey(before: completion.anchor, suggestion: completion.suggestion.remaining) {
                store.rejectPhrase(key)
                phrases.reject(key)
            }
            dismiss()
            if plainEscape {
                // Sent away on purpose: not shown again from the memo either.
                memo.forget()
                escaped(in: bundleID)
                return true
            }
        }

        scheduleRefresh(after: key, in: app)
        if key.flags.contains(.maskShift) { scheduleSelectionCheck() }
        // Perhaps a message was sent: once new messages are on screen, read the new context before the next one is typed.
        if key.code == kVK_Return {
            scheduleWarm(after: 0.8)
            scheduleWindowRead(after: 0.8)
        }
        return false
    }

    /// Types `text`. What is left of the suggestion stays: the word lands where its ghost was, so the overlay only moves once
    /// the app has caught up, without a flicker or a new model call.
    private func accept(_ raw: String, leaving rest: Completion) {
        var text = NSSpellChecker.isAutomaticQuoteSubstitutionEnabled ? CompletionTypography.smartQuotes(raw, after: rest.anchor.last) : raw
        var ahead = rest.suggestion.isEmpty ? writtenAhead(after: rest.anchor + text, from: rest) : nil
        // The model ends the sentence right after the last word: its period comes along with the same key, not with another.
        if prefs.punctuationWithWord, var next = ahead, let mark = next.takeAttachedPunctuation() {
            text += mark
            ahead = next.isEmpty ? nil : next
        }
        // The field changes without a key the tap sees: known again at the next read.
        lastRead = nil
        typeText(text, behind: rest.anchor)
        sampleTaken = true
        store.recordAccepted(text, first: rest.fresh, app: frontApp?.bundleIdentifier)
        if rest.suggestion.isEmpty {
            let anchor = rest.anchor + text
            if continueAtOnce(after: anchor, typed: text, from: rest, ahead: ahead) { return }
            proposal = nil
            overlay.hide()
            followUp(after: anchor)
        } else {
            var rest = rest
            rest.anchor += text
            rest.fresh = false
            proposal = .completion(rest)
            overlay.advance(over: text, remaining: rest.suggestion.remaining)
            settle()
        }
    }

    /// After the last word of a suggestion is taken: when the next one is already written (see `upcoming`), show it right
    /// away, moved past the word just typed as if the app had drawn it already. `settle()` then puts it where the app shows
    /// the cursor. No pause, no read first, no model call: Tab, Tab, Tab goes on as fast as you press it.
    private func continueAtOnce(after anchor: String, typed: String, from previous: Completion, ahead: CompletionSuggestion?) -> Bool {
        guard let suggestion = ahead, overlay.advance(over: typed, remaining: suggestion.remaining) else { return false }
        var next = previous
        next.suggestion = suggestion
        next.anchor = anchor
        next.fresh = true
        next.learned = false
        next.snapshot.before = anchor
        upcoming = nil
        proposal = .completion(next)
        store.recordShown()
        writeAhead(for: next)
        settle()
        return true
    }

    /// The suggestion written ahead (see `upcoming`) for the text `anchor`, when the model is done with it.
    private func writtenAhead(after anchor: String, from previous: Completion) -> CompletionSuggestion? {
        guard let ahead = upcoming, ahead.done, ahead.app == previous.app.bundleIdentifier, ahead.before == anchor, let result = ahead.result else { return nil }
        return CompletionSuggestion.make(raw: spelled(result.text, before: anchor, after: previous.after), before: anchor, after: previous.after,
                                         maxWords: previous.maxWords, truncated: result.truncated, unfinished: result.unfinished)
    }

    /// The model's text in the user's British or American spelling: as the field shows, otherwise as their writing does.
    private func spelled(_ text: String, before: String, after: String) -> String {
        guard prefs.matchSpelling else { return text }
        let habit = CompletionSpelling.habit(in: String(before.suffix(2_000)) + " " + after.prefix(500)).filling(from: writingHabit)
        return CompletionSpelling.apply(habit, to: text, before: before)
    }

    private func dismiss() {
        readToken += 1
        refreshWork?.cancel()
        expected = nil
        selectionWork?.cancel()
        completer?.cancel()
        proposal = nil
        alternatives = nil
        // Whatever Nook typed is no longer what the field is checked against.
        lastTyped = nil
        overlay.hide()
    }

    private func escaped(in bundleID: String?) {
        guard let bundleID else { return }
        switch prefs.escape {
        case .dismiss: break
        case .pauseBriefly: store.pause(app: bundleID, seconds: 10)
        case .offUntilAppSwitch: store.offUntilSwitch = bundleID
        }
    }

    // MARK: Proposals

    /// - Parameters:
    ///   - key: the key just typed, when the text changed through it. When it says what the text becomes (a character, or
    ///     Delete), the model starts on that text right away, while the field is read (see `speculate`).
    private func scheduleRefresh(after key: Key? = nil, in app: NSRunningApplication? = nil) {
        // Reads still under way are for text that is no longer there.
        readToken += 1
        refreshWork?.cancel()
        warmWork?.cancel()
        expected = nil
        if let key, let app, let last = lastRead, last.pid == app.processIdentifier, !last.snapshot.hasSelection,
           let next = CompletionTyping.predicted(before: last.snapshot.before, characters: key.characters,
                                                 delete: key.code == kVK_Delete && key.modifiers == 0,
                                                 commandLike: !key.flags.intersection([.maskCommand, .maskControl]).isEmpty) {
            expected = (last.snapshot.before, next)
        } else {
            // Nook typed something, or the key did something else: the field's text is unknown until it is read again.
            lastRead = nil
        }
        // A key that goes along with what the model is writing leaves that work running.
        let following = follows(expected)
        if !following {
            completer?.cancel()
            upcoming = nil
        }
        let power = self.power
        // Only when asked for (see `CompletionPreferences.suggestNow`).
        if power.onDemand { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refreshProposal() } }
        refreshWork = work
        // With the text predicted, the read checks the app took in the key (see `refreshProposal`): no need to wait first.
        let delay = max(expected == nil ? max(prefs.delayMilliseconds, 30) : prefs.delayMilliseconds, power.minimumDelay)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay) / 1000, execute: work)
        if !following, power.speculates, let expected, let app, let last = lastRead { speculate(on: last.snapshot, before: expected.new, in: app) }
    }

    /// Whether the model's request under way can go on with the text the key made: it continues an earlier point of that text
    /// and tells the engine what was typed since (see `CompletionFollowing`).
    private func follows(_ expected: (old: String, new: String)?) -> Bool {
        guard power.speculates, let expected, let flight = upcoming, !flight.done, flight.app == frontApp?.bundleIdentifier,
              expected.new.count > flight.before.count, expected.new.hasPrefix(flight.before), let completer else { return false }
        return completer.following.follow(String(expected.new.dropFirst(flight.before.count)))
    }

    /// Reads the field on the reading queue; `done` runs on the main queue unless the user did something else meanwhile.
    private func read(in app: NSRunningApplication, done: @escaping (AutocompleteFieldSnapshot?) -> Void) {
        let token = readToken
        let height = NSScreen.screens.first?.frame.height ?? 0
        let screens = NSScreen.screens.map(\.frame)
        let pid = app.processIdentifier
        let checkCode = CompletionPreferences.proseOnly.contains(app.bundleIdentifier ?? "")
        if pid == ProcessInfo.processInfo.processIdentifier {
            // Nook itself: AppKit answers on the main thread, after the key just typed has been handled.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard token == self.readToken else { return }
                    let snapshot = AutocompleteField.readOwn()
                    self.lastRead = snapshot.map { (pid, $0) }
                    done(snapshot)
                }
            }
            return
        }
        readQueue.async {
            let snapshot = AutocompleteField.read(screenHeight: height, screens: screens, checkCode: checkCode)
            // Chromium and Electron build their tree on request: ask again so the next key finds the field.
            if snapshot == nil { AutocompleteField.wake(app) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard token == self.readToken else { return }
                    let snapshot = snapshot.map { self.placed($0, in: app) }.flatMap { self.agentPrompt($0, in: app) }
                    self.lastRead = snapshot.map { (pid, $0) }
                    done(snapshot)
                }
            }
        }
    }

    /// Fills in the cursor when the app did not say where it is this time, from where it said at an earlier read of the same
    /// field, still in the same place (see `CompletionPlacement.carried`). Many apps answer only now and then, while the app
    /// is busy drawing the key just typed.
    private func placed(_ snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication) -> AutocompleteFieldSnapshot {
        var snapshot = snapshot
        let field = "\(app.processIdentifier)|" + fieldKey(for: snapshot, in: app)
        if let caret = snapshot.caret {
            lastCaret = (field, snapshot.fieldFrame, snapshot.before, caret, snapshot.fontName, snapshot.fontSize, snapshot.textColor)
            return snapshot
        }
        // Another field, or the field moved (scrolled, the window dragged): the old place says nothing any more.
        guard let last = lastCaret, last.field == field, last.frame == snapshot.fieldFrame else { return snapshot }
        if snapshot.textColor == nil { snapshot.textColor = last.textColor }
        let font = GhostOverlay.font(name: snapshot.fontName ?? last.fontName, size: snapshot.fontSize ?? last.fontSize,
                                     caretHeight: last.caret.height, scale: prefs.app(app.bundleIdentifier).fontScale)
        snapshot.caret = CompletionPlacement.carried(from: last.caret, before: last.before, to: snapshot.before, field: snapshot.fieldFrame) {
            ($0 as NSString).size(withAttributes: [.font: font]).width
        }
        return snapshot
    }

    /// In a terminal: only the text typed into a coding agent's prompt, with the screen around it left to the context. Nil
    /// when there is none and the terminal is not turned on for the shell as well.
    private func agentPrompt(_ snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication) -> AutocompleteFieldSnapshot? {
        guard let bundleID = app.bundleIdentifier, CompletionTerminal.apps.contains(bundleID) else { return snapshot }
        let shellToo = prefs.isEnabled(inApp: bundleID) || forcedApp == app.processIdentifier
        guard prefs.agentPromptsInTerminals, let prompt = CompletionTerminal.agentPrompt(before: snapshot.before, after: snapshot.after) else {
            return shellToo ? snapshot : nil
        }
        var snapshot = snapshot
        snapshot.before = prompt.before
        snapshot.after = prompt.after
        // The agent writes its state in the window title (a spinner, the task): as the field's name it would make every
        // second a new field and read the context again (see `CompletionFieldKey`).
        snapshot.windowTitle = nil
        snapshot.placeholder = nil
        if snapshot.fontName == nil, let font = CompletionTerminal.configuredFont(for: bundleID) {
            snapshot.fontName = font.name
            if snapshot.fontSize == nil { snapshot.fontSize = font.size.map { CGFloat($0) } }
        }
        return snapshot
    }

    /// How text goes into this app: as the user set it, otherwise one character at a time once the app was seen to take only
    /// the first character of each key event (see `repairDroppedCharacters`).
    private func insertMode(_ bundleID: String?) -> CompletionInsertMode {
        let mode = prefs.app(bundleID).insertMode
        guard mode == .keys, let bundleID, oneByOneApps.contains(bundleID) else { return mode }
        return .oneByOne
    }

    /// Types `text` into the front app. With `base` (the text before the cursor it goes behind), the next reads check the app
    /// took all of it in (see `repairDroppedCharacters`).
    private func typeText(_ text: String, behind base: String? = nil) {
        let bundleID = frontApp?.bundleIdentifier
        lastTyped = base.map { (bundleID, $0, text) }
        AutocompleteTyper.type(text, mode: insertMode(bundleID))
    }

    /// When the app took in only part of what Nook just typed (it reads one character per key event), deletes that part and
    /// types it again one character at a time, and from now on always types into that app that way. True when it did.
    private func repairDroppedCharacters(_ snapshot: AutocompleteFieldSnapshot?, in app: NSRunningApplication) -> Bool {
        guard let typed = lastTyped, let snapshot, let bundleID = app.bundleIdentifier, typed.app == bundleID, insertMode(bundleID) == .keys,
              let count = CompletionPlacement.droppedCharacters(typed: typed.text, base: typed.base, actual: snapshot.before) else { return false }
        lastTyped = nil
        oneByOneApps.insert(bundleID)
        UserDefaults.standard.set(oneByOneApps.sorted(), forKey: Self.oneByOneKey)
        lastRead = nil
        AutocompleteTyper.replace(last: count, with: typed.text, mode: .oneByOne)
        return true
    }

    /// Runs `body` (a read of the field) after `interval`, or sooner, as soon as the app reports the field changed (see
    /// `AutocompleteFieldObserver`). Dropped when the user did something else meanwhile.
    private func readAgain(after interval: TimeInterval, _ body: @escaping () -> Void) {
        let token = readToken
        rereadSerial += 1
        let serial = rereadSerial
        reread = (serial, { [weak self] in if token == self?.readToken { body() } })
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            MainActor.assumeIsolated { self?.runReread(serial) }
        }
    }

    /// - Parameter serial: only that read (its timer ran out); nil for whichever is waiting.
    private func runReread(_ serial: Int? = nil) {
        guard let pending = reread, serial == nil || pending.serial == serial else { return }
        reread = nil
        pending.run()
    }

    private func fieldChanged(_ change: AutocompleteFieldObserver.Change) {
        switch change {
        case .text:
            runReread()
        case .focus:
            // Another field: its text is not the one read last, and its context can go into the model before the first key.
            lastRead = nil
            forcedApp = nil
            scheduleWarm(after: 0.05)
            // Moved here with the keyboard, perhaps from another conversation in the same window.
            scheduleWindowRead(after: Self.clickReadDelay)
        }
    }

    /// - Parameter eager: asked for with the `suggestNow` key: the lower bar of a request.
    private func refreshProposal(eager: Bool = false, attempt: Int = 0) {
        refreshWork = nil
        guard let app = frontApp, isActive(in: app) else { return }
        let expected = self.expected
        read(in: app) { [weak self] snapshot in
            guard let self else { return }
            // Read before the app took in the key (it still shows the text before it), or something else changed the text:
            // look again in a moment rather than suggest for text that is about to change.
            if let snapshot, let expected, snapshot.before != expected.new,
               attempt < (snapshot.before == expected.old ? self.expectAttempts : self.unexpectedAttempts) {
                self.readAgain(after: self.expectInterval) { self.refreshProposal(eager: eager, attempt: attempt + 1) }
                return
            }
            if let snapshot { self.propose(for: snapshot, in: app, continuing: eager) }
        }
    }

    /// Starts the model on the text the field will hold once the app has taken in the key just typed, while the field is
    /// still being read: the read and the model's work overlap instead of following each other. Nothing shows until the read
    /// confirms the text: `requestCompletion` takes the result from `upcoming` only when the field holds exactly `before`.
    private func speculate(on last: AutocompleteFieldSnapshot, before: String, in app: NSRunningApplication) {
        guard let model = activeModel, completer != nil, isActive(in: app), prefs.isEnabled(onSite: last.site) else { return }
        var next = last
        next.before = before
        let bundleID = app.bundleIdentifier
        let midLine = prefs.midLine(inApp: bundleID)
        guard !skipsCode(next, in: app), CompletionPolicy(midLine: midLine).shouldComplete(before: before, after: next.after, hasSelection: false),
              !(prefs.emoji && CompletionEmojiCatalog.query(in: before) != nil),
              !(prefs.emoji && prefs.emoticons && CompletionEmojiCatalog.emoticon(endingAt: before) != nil),
              !(prefs.typos && prefs.holdOnTypo && AutocompleteTypos.suspectsWordBeingTyped(in: before, known: typoKnown)),
              // Shown from the memo or the user's own phrases, without the model.
              memo.recall(before: before, field: fieldKey(for: next, in: app)) == nil,
              learnedPhrase(before: before, app: bundleID, maxWords: suggestionWords) == nil else { return }
        let options = completionOptions(before: before, continuing: false)
        let prompt = self.prompt(for: next, in: app)
        let field = fieldKey(for: next, in: app)
        let branches = power.branches ? rememberBranches(before: before, field: field) : nil
        let task = Task { () -> CompletionResult? in
            guard let completer = await loadedCompleter(for: model) else { return nil }
            let result = await completer.complete(prompt: prompt, options: options, partial: nil, branches: branches)
            if let result { memo.remember(result, before: before, field: field) }
            if upcoming?.before == before {
                upcoming?.done = true
                upcoming?.result = result
            }
            return result
        }
        upcoming = Upcoming(app: bundleID, before: before, task: task)
    }

    /// Keeps the other ways the text could go on (see `LlamaCompleter.branch`): when the user types into one of them instead
    /// of the suggestion, it shows at once.
    private func rememberBranches(before: String, field: String) -> @Sendable ([CompletionResult]) -> Void {
        { [weak self] results in
            Task { @MainActor in
                for result in results { self?.memo.remember(result, before: before, field: field, branch: true) }
            }
        }
    }

    private func fieldKey(for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication) -> String {
        CompletionFieldKey.make(app: app.bundleIdentifier, site: snapshot.site, placeholder: snapshot.placeholder, windowTitle: snapshot.windowTitle)
    }

    /// The longest suggestion: the user's setting, shorter on battery when asked.
    private var suggestionWords: Int {
        guard let short = power.maxWords else { return prefs.maxWords }
        return min(prefs.maxWords, short)
    }

    /// The model is asked for this many words first, and the suggestion shows as soon as they are written; the rest (up to
    /// `suggestionWords`) is written right after and added to it in one go (see `extend`). The model spends about 15 ms per
    /// token, so a whole suggestion took twice as long to appear, while most suggestions are taken a word or two at a time.
    /// Measured on 16 messages (Gemma 4 E4B, M3 Max): first suggestion after 66 ms instead of 123 (median), same typing saved.
    static let firstWords = 2

    private func completionOptions(before: String, continuing: Bool) -> CompletionOptions {
        var options = CompletionOptions(maxWords: min(suggestionWords, Self.firstWords), eagerness: prefs.eagerness)
        if continuing { options = options.continuing() }
        options.heal = Self.heals(before)
        options.candidates = suggestionCandidates
        return options
    }

    /// How many suggestions to write side by side and pick the surest of (see `CompletionRanking`); one on battery when
    /// branches are off. The engine writes as many of these as it can (`CompletionEngine.candidateLimit`).
    private var suggestionCandidates: Int { power.branches ? Self.rankedCandidates : 1 }
    private static let rankedCandidates = 3

    /// Reads the prompt for the focused field into the model ahead of the next key. The context before the typed text
    /// (memory, screen, samples) is most of the prompt; when it is new (another app or field, a message sent, the window's
    /// text just read) the model would otherwise read all of it on that key, which on a larger model takes seconds.
    private var lastWarm: (pid: pid_t, date: Date)?
    private static let warmGap: TimeInterval = 3

    private func scheduleWarm(after seconds: TimeInterval) {
        warmWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.warmFocusedField() } }
        warmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func warmFocusedField() {
        // On battery the context is read in with the first key: a click alone is often just a click.
        guard power.warms, completer != nil, let app = frontApp, isActive(in: app) else { return }
        // Every click warms: a few clicks in a row in the same app read the field (and run the model) once.
        let now = Date()
        if let last = lastWarm, last.pid == app.processIdentifier, now.timeIntervalSince(last.date) < Self.warmGap { return }
        lastWarm = (app.processIdentifier, now)
        read(in: app) { [weak self] snapshot in
            guard let self, let snapshot, !snapshot.hasSelection, self.prefs.isEnabled(onSite: snapshot.site), !self.skipsCode(snapshot, in: app),
                  let completer = self.completer else { return }
            completer.warm(prompt: self.prompt(for: snapshot, in: app))
        }
    }

    /// - Parameter continuing: right after a whole suggestion was taken (see `CompletionOptions.continuing()`).
    private func propose(for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication, continuing: Bool = false) {
        // Runs for every keystroke: publish only a new site, so Settings does not redraw while you type.
        if lastSite != snapshot.site { lastSite = snapshot.site }
        let forced = forcedApp == app.processIdentifier
        guard forced || prefs.isEnabled(onSite: snapshot.site), !skipsCode(snapshot, in: app) else { return }
        record(snapshot, app: app.bundleIdentifier)
        if snapshot.hasSelection { return }
        if !forced, !prefs.smallFields, let field = snapshot.fieldFrame, field.width > 0, field.width < 150 { return }

        if prefs.emoji, let anchor = snapshot.cardAnchor, let query = CompletionEmojiCatalog.query(in: snapshot.before) {
            let context = String(snapshot.before.dropLast(query.count + 1))
            let choices = emojiChoices(for: query, context: context)
            // A colon with no emoji by that name is just a colon.
            guard !choices.isEmpty else { return }
            let picker = EmojiPicker(query: query, choices: choices, anchor: anchor, context: context)
            proposal = .emoji(picker)
            showEmojiPicker(picker)
            return
        }

        // ":-)" just typed: its emoji, taken with the accept key in place of the emoticon.
        if prefs.emoji, prefs.emoticons, let caret = snapshot.cardAnchor, let found = CompletionEmojiCatalog.emoticon(endingAt: snapshot.before) {
            proposal = .replacement(delete: found.emoticon.count, insert: found.emoji, word: found.emoticon)
            overlay.showCard(card(NSAttributedString(string: found.emoji, attributes: [.foregroundColor: NSColor.labelColor])), below: caret)
            return
        }

        // Text Nook just typed itself is the model's own spelling: no need to check it.
        if prefs.typos, !continuing, let fix = AutocompleteTypos.fix(for: snapshot.before, known: typoKnown),
           prefs.showTypoFixes || !fix.typedOn {
            // Never build a suggestion on a likely typo.
            if prefs.showTypoFixes, let caret = snapshot.caret {
                proposal = .replacement(delete: fix.deleteCount, insert: fix.replacement, word: fix.original)
                let text = NSMutableAttributedString(string: fix.original, attributes: [
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor,
                ])
                text.append(NSAttributedString(string: "  " + fix.corrected, attributes: [.foregroundColor: NSColor.labelColor]))
                overlay.showCard(card(text), below: caret)
            }
            return
        }
        // The word being typed is already misspelled: a suggestion would only finish the mistake.
        if prefs.typos, prefs.holdOnTypo, !continuing, AutocompleteTypos.suspectsWordBeingTyped(in: snapshot.before, known: typoKnown) { return }

        requestCompletion(for: snapshot, in: app, continuing: continuing)
    }

    private func requestCompletion(for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication, continuing: Bool) {
        let bundleID = app.bundleIdentifier
        let midLine = prefs.midLine(inApp: bundleID)
        let policy = CompletionPolicy(midLine: midLine)
        guard policy.shouldComplete(before: snapshot.before, after: snapshot.after, hasSelection: snapshot.hasSelection) else {
            // An empty field (a message just sent, the conversation on screen changed): read its prompt into the model now, so
            // the first letter of the next message only adds that letter and the suggestion shows at once.
            if power.warms, !snapshot.hasSelection, snapshot.before.allSatisfy(\.isWhitespace), let completer {
                completer.warm(prompt: prompt(for: snapshot, in: app))
            }
            return
        }
        let options = completionOptions(before: snapshot.before, continuing: continuing)
        let maxWords = suggestionWords
        let token = readToken
        // Without `midLine` only closing punctuation can follow (see `CompletionPolicy`); the suggestion stops before it.
        let after = snapshot.after
        let field = fieldKey(for: snapshot, in: app)
        // This text continues a suggestion made a moment ago in this field: show the rest of it at once.
        if let recalled = memo.recall(before: snapshot.before, field: field) {
            Log.autocomplete.debug("suggestion served from: memo")
            upcoming = nil
            present(recalled.text, truncated: recalled.truncated, unfinished: recalled.unfinished, token: token, snapshot: snapshot,
                    after: after, maxWords: maxWords, app: app)
            if proposal != nil {
                scheduleUnload()
                return
            }
        }
        // A phrase the user nearly always writes this way: shown at once, without waiting for the model.
        if let learned = learnedPhrase(before: snapshot.before, app: bundleID, maxWords: maxWords) {
            Log.autocomplete.debug("suggestion served from: learned phrase")
            upcoming = nil
            present(learned, truncated: false, token: token, snapshot: snapshot, after: after, maxWords: maxWords, app: app, learned: true)
            if proposal != nil { return }
        }
        guard let model = activeModel else { return }
        let prompt = self.prompt(for: snapshot, in: app)
        // Written ahead while the last suggestion was on screen, or started on the key just typed (see `speculate`): no need
        // to ask the model again.
        // What it wrote may start at an earlier point of the text (see `follows`).
        let flight = upcoming.flatMap { $0.app == bundleID && snapshot.before.hasPrefix($0.before) ? $0 : nil }
        let ahead = flight?.task
        // Still running: the next key can go along with it too.
        if flight == nil || flight?.done == true { upcoming = nil }
        asking = (token, false, continuing)
        // Where each suggestion came from and how long it took, to see where the time goes (Console: subsystem nl.imdigital.nook,
        // category autocomplete, "served from"). Cold: the model was not in memory yet.
        let started = DispatchTime.now().uptimeNanoseconds
        let path = ahead != nil ? "written ahead" : completer == nil ? "model (cold)" : "model"
        Task {
            defer {
                finishAsking(token)
                let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                Log.autocomplete.info("suggestion served from: \(path, privacy: .public) in \(milliseconds, format: .fixed(precision: 1)) ms")
            }
            if let ahead, let base = flight?.before, let result = await ahead.value {
                memo.remember(result, before: base, field: field)
                guard token == readToken else { return }
                if let rest = memo.recall(before: snapshot.before, field: field) {
                    // Written for exactly this text: its rest can still be written after it.
                    present(rest.text, truncated: rest.truncated, unfinished: rest.unfinished, token: token, snapshot: snapshot,
                            after: after, maxWords: maxWords, app: app, written: base == snapshot.before ? result : nil)
                    return
                }
            }
            guard let completer = await loadedCompleter(for: model), token == readToken else { return }
            // The whole suggestion at once, never word by word as the model writes it.
            let branches = power.branches ? rememberBranches(before: snapshot.before, field: field) : nil
            let result = await completer.complete(prompt: prompt, options: options, partial: nil, branches: branches)
            scheduleUnload()
            if let result {
                memo.remember(result, before: snapshot.before, field: field)
                present(result.text, truncated: result.truncated, unfinished: result.unfinished, token: token, snapshot: snapshot,
                        after: after, maxWords: maxWords, app: app, written: result)
            }
        }
    }

    /// The model is done with the request made at `token`, whether or not it showed something.
    private func finishAsking(_ token: Int) {
        guard asking?.token == token else { return }
        asking?.done = true
    }

    /// Shows a suggestion for the text of `snapshot`, unless the user has done something since (`token`) or something else is
    /// on screen.
    /// - Parameter written: the model's result the text comes from, when it was written for exactly this text: one that
    ///   stopped at `firstWords` is then written on (see `extend`).
    private func present(_ text: String, truncated: Bool, unfinished: Bool = false, token: Int, snapshot: AutocompleteFieldSnapshot,
                         after: String, maxWords: Int, app: NSRunningApplication, learned: Bool = false, written: CompletionResult? = nil) {
        guard token == readToken, alternatives == nil, proposal == nil,
              let suggestion = CompletionSuggestion.make(raw: spelled(text, before: snapshot.before, after: after), before: snapshot.before, after: after,
                                                         maxWords: maxWords, truncated: truncated, unfinished: unfinished) else { return }
        let completion = Completion(suggestion: suggestion, anchor: snapshot.before, snapshot: snapshot, app: app, after: after, maxWords: maxWords,
                                    learned: learned)
        proposal = .completion(completion)
        show(suggestion, for: snapshot, in: app)
        store.recordShown()
        if let written, written.reachedWordLimit, let sure = written.sequenceProbability,
           suggestion.remaining.completionWordCount < maxWords, case .completion(let shown) = proposal,
           shown.suggestion.remaining == suggestion.remaining {
            extend(completion, after: sure)
        } else {
            writeAhead(for: completion)
        }
    }

    /// Writes the rest of a suggestion that stopped at `firstWords` (with certainty `sure`), as if the model had gone on, and
    /// adds it to the suggestion in one go while that is still on screen. Taken or typed through in part meanwhile, it is added
    /// after what is left; taken whole, it is the next suggestion (it is `upcoming`, see `continueAtOnce`).
    private func extend(_ completion: Completion, after sure: Float) {
        guard let model = activeModel else { return }
        var next = completion.snapshot
        next.before = completion.anchor + completion.suggestion.remaining
        let before = next.before
        let prompt = self.prompt(for: next, in: completion.app)
        let words = completion.suggestion.remaining.completionWordCount
        var options = CompletionOptions(maxWords: completion.maxWords, eagerness: prefs.eagerness)
            .extending(after: sure, maxWords: completion.maxWords - words)
        options.heal = Self.heals(before)
        let field = fieldKey(for: next, in: completion.app)
        let task = Task { () -> CompletionResult? in
            guard let completer = await loadedCompleter(for: model) else { return nil }
            let result = await completer.complete(prompt: prompt, options: options, partial: nil)
            if let result { memo.remember(result, before: before, field: field) }
            if upcoming?.before == before {
                upcoming?.done = true
                upcoming?.result = result
            }
            if let result { added(result, after: before, maxWords: options.maxWords) }
            return result
        }
        upcoming = Upcoming(app: completion.app.bundleIdentifier, before: before, task: task)
    }

    /// The rest written by `extend` for the text `before`: added to the suggestion on screen when that still leads up to it.
    private func added(_ result: CompletionResult, after before: String, maxWords: Int) {
        guard case .completion(var current) = proposal, current.anchor + current.suggestion.remaining == before,
              let tail = CompletionSuggestion.make(raw: spelled(result.text, before: before, after: current.after), before: before,
                                                   after: current.after, maxWords: maxWords, truncated: result.truncated,
                                                   unfinished: result.unfinished) else { return }
        let whole = CompletionSuggestion(current.suggestion.remaining + tail.remaining)
        if let shown = overlay.redraw(whole.remaining) {
            // Only what fits on the line is on screen, and only that can be taken (see `show`).
            current.suggestion = CompletionSuggestion(shown)
        } else if current.inCard, let anchor = current.snapshot.cardAnchor, current.anchor == current.snapshot.before {
            current.suggestion = whole
            overlay.showCard(card(whole.remaining.trimmingCharacters(in: .whitespaces)), below: anchor)
        } else {
            return
        }
        upcoming = nil
        proposal = .completion(current)
        writeAhead(for: current)
    }

    /// Starts writing how the text goes on after the whole suggestion on screen (see `upcoming`).
    private func writeAhead(for completion: Completion) {
        // On battery the next suggestion is written once the last word is taken, not for every one that shows.
        guard power.writesAhead, let model = activeModel else { return }
        let rest = completion.suggestion.remaining
        let typed = NSSpellChecker.isAutomaticQuoteSubstitutionEnabled ? CompletionTypography.smartQuotes(rest, after: completion.anchor.last) : rest
        var next = completion.snapshot
        next.before = completion.anchor + typed
        let before = next.before
        let prompt = self.prompt(for: next, in: completion.app)
        var options = CompletionOptions(maxWords: completion.maxWords, eagerness: prefs.eagerness).continuing()
        options.heal = Self.heals(before)
        options.candidates = suggestionCandidates
        let field = fieldKey(for: next, in: completion.app)
        let task = Task { () -> CompletionResult? in
            guard let completer = await loadedCompleter(for: model) else { return nil }
            let result = await completer.complete(prompt: prompt, options: options, partial: nil)
            if let result { memo.remember(result, before: before, field: field) }
            if upcoming?.before == before {
                upcoming?.done = true
                upcoming?.result = result
            }
            return result
        }
        upcoming = Upcoming(app: completion.app.bundleIdentifier, before: before, task: task)
    }

    /// The cursor stands right after a letter or digit, so the model has to finish that word first, or right after a space,
    /// so it has to start with one (see `CompletionOptions.heal`).
    private static func heals(_ before: String) -> Bool {
        guard let last = before.last else { return false }
        return last.isLetter || last.isNumber || last == " "
    }

    /// After the last word of a suggestion is taken: waits until the app shows it, then suggests again right away, without
    /// the pause after a key (the next suggestion is usually written already, see `upcoming`).
    private func followUp(after anchor: String, attempt: Int = 0) {
        if attempt == 0 { readToken += 1 }
        guard let app = frontApp, isActive(in: app) else { return }
        read(in: app) { [weak self] snapshot in
            guard let self else { return }
            if let snapshot, snapshot.before == anchor {
                self.lastTyped = nil
                self.propose(for: snapshot, in: app, continuing: true)
            } else if attempt < self.settleAttempts {
                self.readAgain(after: self.settleInterval) { self.followUp(after: anchor, attempt: attempt + 1) }
            } else if self.repairDroppedCharacters(snapshot, in: app) {
                self.followUp(after: anchor)
            } else {
                self.scheduleRefresh()
            }
        }
    }

    /// Builds the prompt. Everything around the typed text (instructions, memory, screen, clipboard, writing samples, where you
    /// write) is taken once per field and then kept: it comes before the text in the prompt, so if it changed with every key
    /// the model would have to read the whole prompt again. With it fixed, a key costs only the last few tokens.
    /// - Parameter replacing: the selected word the user wants another word for; only for this prompt, never kept.
    private func prompt(for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication, replacing: String? = nil) -> CompletionPrompt {
        let bundleID = app.bundleIdentifier
        let key = CompletionFieldKey.make(app: bundleID, site: snapshot.site, placeholder: snapshot.placeholder, windowTitle: snapshot.windowTitle)
        // A message was sent (the field emptied), or the context is a few minutes old: new messages may have come in, so read
        // the screen again. Rarely enough that the prompt cache still pays off.
        let length = snapshot.before.count + snapshot.after.count
        let sent = fieldLength.map { $0.key == key && $0.length >= 8 && length < $0.length / 2 } ?? false
        fieldLength = (key, length)
        contextField = (key, app, snapshot)
        if let saved = fieldContext, saved.key == key, sent || Date().timeIntervalSince(saved.made) > Self.contextSeconds {
            fieldContext = nil
            if windowText?.key == key { windowText?.stale = true }
        }
        // New messages may have come in while typing. The context stays as it is unless the window turns out to say otherwise.
        if let read = windowText, read.key == key, read.picture, !windowReading, usesPicture(of: app),
           Date().timeIntervalSince(read.read) > Self.pictureSeconds {
            readWindow(key: key, app: app, snapshot: snapshot)
        }
        if let saved = fieldContext, saved.key == key {
            var input = saved.context
            input.before = snapshot.before
            input.after = snapshot.after
            input.replacing = replacing
            return builder.build(input)
        }
        var input = CompletionContext(before: "")
        input.instructions = prefs.instructions(app: bundleID, site: snapshot.site)
        if prefs.windowContext {
            input.appName = app.localizedName
            input.windowTitle = snapshot.windowTitle
            input.fieldHint = snapshot.placeholder
            input.site = snapshot.site
        }
        // Nook never reads its own windows (see `ScreenReader.excludedBundles`).
        if prefs.screenContext, bundleID != nil, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            if let read = windowText, read.key == key, let text = read.text, !text.isEmpty { input.screenText = text }
            if windowText?.key != key || windowText?.stale == true { readWindow(key: key, app: app, snapshot: snapshot) }
        }
        if prefs.clipboardContext {
            let board = NSPasteboard.general
            if clipboardSeen?.count != board.changeCount { clipboardSeen = (board.changeCount, Date()) }
            let recent = clipboardSeen.map { Date().timeIntervalSince($0.date) < Self.clipboardSeconds } ?? false
            // Password managers mark secrets as concealed, and tools mark what they put there for a moment (transient) or
            // made up themselves (auto-generated): none of it is something the user copied to write about (nspasteboard.org).
            let marked = Set(["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"])
            let concealed = board.types?.contains { marked.contains($0.rawValue) } ?? false
            if recent, !concealed { input.clipboard = board.string(forType: .string).map { CompletionPrivacy.sanitize($0) } }
        }
        // Memories and earlier writing are picked for what this field is about (the conversation, the mail, the page) rather
        // than the newest or strongest overall: unrelated ones pull the model toward other people and other subjects.
        let topic = input.topic(before: snapshot.before + snapshot.after, windowTitle: snapshot.windowTitle, site: snapshot.site,
                                fieldHint: snapshot.placeholder)
        if prefs.memoryContext { input.facts = facts(topic) }
        if prefs.learn, prefs.personalStrength > 0, let bundleID {
            input.samples = store.samples.relevant(for: bundleID, about: topic, excluding: snapshot.before + snapshot.after, limit: 2)
            input.phrases = frequentPhrases
        }
        fieldContext = (key, Date(), input)
        input.before = snapshot.before
        input.after = snapshot.after
        input.replacing = replacing
        return builder.build(input)
    }

    /// Whether the text around a field comes from a picture of the window (see `CompletionScreenCapture`).
    private func usesPicture(of app: NSRunningApplication) -> Bool {
        guard readsScreen(), ScreenAccess.isUsable else { return false }
        return !ScreenReader.excludedBundles.contains(app.bundleIdentifier ?? "")
    }

    /// Reads the window again a moment from now, when the app has drawn what the click or Return did to it.
    private func scheduleWindowRead(after seconds: TimeInterval) {
        windowWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                // On battery a click alone is often just a click (see `warmFocusedField`).
                guard let self, self.power.warms, let field = self.contextField, field.app == self.frontApp,
                      self.windowText?.picture == true, self.windowText?.key == field.key,
                      self.prefs.screenContext, self.usesPicture(of: field.app) else { return }
                self.windowText?.stale = true
                self.readWindow(key: field.key, app: field.app, snapshot: field.snapshot)
            }
        }
        windowWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Gets the text around the field being written in, off the main thread, and takes it into the prompt when it says
    /// something new. As in Cotypist it comes from a picture of the window: recognition reads what any app draws, and only the
    /// field's column is kept (see `CompletionScreenColumn`). Without Screen Recording, or with no text in the picture, it
    /// is read through Accessibility (`AppTextReader.textAroundFocus`), which asks the app about every element and so only
    /// happens once per field context. Until a read is done suggestions go on without it, so a slow app never holds up the
    /// first one.
    private func readWindow(key: String, app: NSRunningApplication, snapshot: AutocompleteFieldSnapshot) {
        guard !windowReading else {
            windowReadAgain = true
            return
        }
        windowReading = true
        if windowText?.key != key { windowText = (key, nil, Date(), false, false) }
        let pid = app.processIdentifier
        let limit = builder.maxContextLength * 3
        let own = snapshot.before + snapshot.after
        let field = snapshot.fieldFrame
        let picture = usesPicture(of: app)
        Task {
            let started = DispatchTime.now().uptimeNanoseconds
            var text = picture ? await CompletionScreenCapture.text(pid: pid, field: field, own: own) : nil
            let path = text == nil ? "accessibility" : "picture"
            if text == nil {
                text = await withCheckedContinuation { continuation in
                    windowQueue.async {
                        continuation.resume(returning: AppTextReader.textAroundFocus(pid: pid, limit: limit).map { text in
                            CompletionScreenText.prose(own.isEmpty ? text : text.replacingOccurrences(of: own, with: ""))
                        })
                    }
                }
            }
            let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            Log.autocomplete.info("window read (\(path, privacy: .public)): \(milliseconds, format: .fixed(precision: 1)) ms, \(text?.count ?? 0) characters")
            windowFinished(key: key, text: text.map { CompletionPrivacy.sanitize($0) }, picture: path == "picture")
        }
    }

    private func windowFinished(key: String, text: String?, picture: Bool) {
        windowReading = false
        defer {
            if windowReadAgain {
                windowReadAgain = false
                if let field = contextField { readWindow(key: field.key, app: field.app, snapshot: field.snapshot) }
            }
        }
        guard windowText?.key == key else { return }
        let changed = (text ?? "") != (windowText?.text ?? "")
        windowText = (key, text, Date(), false, picture)
        guard changed, fieldContext?.key == key else { return }
        // Build the field's context again with the window in it, and read it into the model now rather than on the next key.
        // What was suggested was meant for the old window.
        fieldContext = nil
        memo.forget()
        lastWarm = nil
        scheduleWarm(after: 0)
    }

    /// After typing or taking part of a suggestion: waits until the app's text is what the rest continues, then moves the
    /// overlay to the new cursor.
    private func settle(attempt: Int = 0) {
        if attempt == 0 { readToken += 1 }
        guard case .completion = proposal, let app = frontApp, isActive(in: app) else { return }
        read(in: app) { [weak self] snapshot in
            guard let self, case .completion(let completion) = self.proposal else { return }
            if let snapshot, !snapshot.hasSelection, snapshot.before == completion.anchor {
                self.lastTyped = nil
                self.show(completion.suggestion, for: snapshot, in: app)
            } else if attempt < self.settleAttempts {
                self.readAgain(after: self.settleInterval) { self.settle(attempt: attempt + 1) }
            } else if self.repairDroppedCharacters(snapshot, in: app) {
                self.settle()
            } else {
                // The app did something else with the text (autocorrect, formatting): start over.
                self.dismiss()
                self.scheduleRefresh()
            }
        }
    }

    private func show(_ suggestion: CompletionSuggestion, for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication) {
        // A suggestion asked for before a composer drew a name of its own comes back too late: the name stays.
        if !standAsideReasons.isEmpty, app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
        let rule = prefs.app(app.bundleIdentifier)
        // Words or a period after the cursor: grey text drawn over them cannot be read, so the card shows it instead.
        let lineAfter = snapshot.after.prefix { !$0.isNewline }
        if let caret = snapshot.caret, prefs.inlineGhost, lineAfter.allSatisfy(\.isWhitespace) {
            let font = GhostOverlay.font(name: snapshot.fontName, size: snapshot.fontSize, caretHeight: caret.height, scale: rule.fontScale)
            let color = GhostOverlay.color(for: snapshot.textColor, neutral: rule.neutralColor)
            let shown = overlay.showGhost(suggestion.remaining, at: caret, font: font, color: color, limit: snapshot.fieldFrame.map { $0.maxX - 4 },
                                          verticalOffset: rule.verticalOffset)
            if !shown.isEmpty {
                // Only what is on screen can be taken: Tab must never type words you did not see.
                if shown.count < suggestion.remaining.count, case .completion(var completion) = proposal {
                    completion.suggestion = CompletionSuggestion(shown)
                    proposal = .completion(completion)
                }
                return
            }
        }
        // No room in the line, no cursor position, or the card style chosen: a card under the cursor or the field.
        if let anchor = snapshot.cardAnchor {
            overlay.showCard(card(suggestion.remaining.trimmingCharacters(in: .whitespaces)), below: anchor)
            if case .completion(var completion) = proposal {
                completion.inCard = true
                proposal = .completion(completion)
            }
        } else {
            proposal = nil
            overlay.hide()
        }
    }

    /// The picker's emoji for a name, with the default yellow of each next to it when asked for (see `neutralEmoji`).
    private func emojiChoices(for query: String, context: String) -> [CompletionEmoji] {
        let limit = Self.emojiColumns * 4
        let choices = CompletionEmojiCatalog.choices(for: query, recent: store.recentEmoji, limit: limit, context: context)
        guard prefs.neutralEmoji else { return choices }
        return Array(CompletionEmojiCatalog.withNeutralVariants(choices, skinTone: prefs.skinTone).prefix(limit))
    }

    /// Types the emoji at `index` in place of the colon and the name.
    private func take(_ index: Int, from picker: EmojiPicker) {
        let emoji = picker.choices[index]
        let rendered = CompletionEmojiCatalog.render(emoji, skinTone: prefs.skinTone, gender: prefs.emojiGender)
        dismiss()
        AutocompleteTyper.replace(last: picker.query.count + 1, with: rendered, mode: insertMode(frontApp?.bundleIdentifier))
        store.recordAccepted(rendered, first: true, app: frontApp?.bundleIdentifier)
        store.recordEmoji(emoji.character)
        scheduleRefresh()
    }

    /// The picker's name after `key`: one more letter, or one fewer for Delete. Nil when the key ends the name (a space,
    /// punctuation, or Delete right after the colon, which takes the colon away).
    private func emojiQuery(_ query: String, after key: Key) -> String? {
        if key.code == kVK_Delete { return query.isEmpty || key.modifiers != 0 ? nil : String(query.dropLast()) }
        guard key.characters.count == 1, let character = key.characters.first, character.isASCII,
              character.isLetter || character.isNumber || "_+-".contains(character), query.count < 30 else { return nil }
        return query + key.characters
    }

    /// How far an arrow key moves through the picker: one to the side, a row up or down. Nil for other keys.
    private func emojiStep(_ code: Int) -> Int? {
        switch code {
        case kVK_LeftArrow: return -1
        case kVK_RightArrow: return 1
        case kVK_UpArrow: return -Self.emojiColumns
        case kVK_DownArrow: return Self.emojiColumns
        default: return nil
        }
    }

    /// The picker under the cursor: a grid of emoji with the selected one marked, the numbers 1 to 9 in the row with the
    /// selection, and the selected one's name below.
    private func showEmojiPicker(_ picker: EmojiPicker) {
        let emoji = picker.choices.map { CompletionEmojiCatalog.render($0, skinTone: prefs.skinTone, gender: prefs.emojiGender) }
        let name = ":\(picker.choices[picker.selected].shortcodes[0]):"
        overlay.showEmojiPicker(emoji, selected: picker.selected, columns: Self.emojiColumns, name: name,
                                hint: "1–9  ←→↑↓  " + prefs.acceptWord.label + " ↩", below: picker.anchor)
        // Where the emoji are now, for clicks.
        publishTapState()
    }

    private func card(_ text: String) -> NSAttributedString {
        card(NSAttributedString(string: text, attributes: [.foregroundColor: NSColor.labelColor]))
    }

    /// The font and the accept-key hint every card has.
    private func card(_ text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        result.append(NSAttributedString(string: "   " + prefs.acceptWord.label, attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
        result.addAttribute(.font, value: NSFont.systemFont(ofSize: 13), range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: Other words

    private func scheduleSelectionCheck() {
        selectionWork?.cancel()
        guard prefs.wordAlternatives, prefs.autoAlternatives else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.showAlternatives(selectionOnly: true) } }
        selectionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Words to pick by number: for the selected word, or, without a selection, instead of the word Nook would suggest next.
    /// - Parameter selectionOnly: only for a selected word (shown by itself after selecting, not after every click).
    private func showAlternatives(selectionOnly: Bool = false) {
        guard let app = frontApp, isActive(in: app) else { return }
        var suggested = ""
        if case .completion(let completion) = proposal { suggested = completion.suggestion.nextChunk().trimmingCharacters(in: .whitespaces) }
        if !selectionOnly { dismiss() }
        read(in: app) { [weak self] snapshot in
            guard let self, let snapshot, !selectionOnly || snapshot.hasSelection else { return }
            if selectionOnly { self.dismiss() }
            self.showAlternatives(for: snapshot, in: app, suggested: suggested)
        }
    }

    private func showAlternatives(for snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication, suggested: String) {
        let anchor: CGRect?
        let current: String
        if snapshot.hasSelection {
            guard CompletionTextAnalysis.isSingleWord(snapshot.selectedText) else { return }
            anchor = snapshot.selectionRect ?? snapshot.caret
            current = snapshot.selectedText.trimmingCharacters(in: .whitespaces)
        } else {
            anchor = snapshot.cardAnchor
            current = suggested
        }
        guard let anchor, let model = activeModel else { return }
        let token = readToken
        // After a space only whole words fit; in the middle of a word, only ways to finish it.
        let afterSpace = snapshot.before.last?.isWhitespace ?? true
        let prompt = self.prompt(for: snapshot, in: app, replacing: snapshot.hasSelection ? current : nil)
        // For a selected word the rest of the sentence is known: the words it reads on best after come first.
        let following = snapshot.hasSelection ? snapshot.after : ""
        Task {
            guard let completer = await loadedCompleter(for: model) else { return }
            let words = await completer.alternatives(prompt: prompt, excluding: current, followedBy: following, count: 10)
            guard proposal == nil, token == readToken else { return }
            let capitalized = snapshot.hasSelection && (current.first?.isUppercase ?? false)
            let choices = words
                .filter { $0.hasPrefix(" ") == afterSpace || snapshot.before.isEmpty }
                .map { afterSpace ? String($0.drop { $0 == " " }) : $0 }
                .map { capitalized ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }
                .prefix(5)
            guard !choices.isEmpty else { return }
            alternatives = Array(choices)
            let text = NSMutableAttributedString()
            for (index, choice) in choices.enumerated() {
                text.append(NSAttributedString(string: "\(index + 1)  ", attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
                text.append(NSAttributedString(string: choice + (index < choices.count - 1 ? "\n" : ""), attributes: [.foregroundColor: NSColor.labelColor]))
            }
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: 13), range: NSRange(location: 0, length: text.length))
            overlay.showCard(text, below: anchor)
        }
    }

    // MARK: Learning

    /// A suggestion from the user's own phrases, when learning is on here.
    private func learnedPhrase(before: String, app bundleID: String?, maxWords: Int) -> String? {
        guard prefs.learn, prefs.app(bundleID).learn else { return nil }
        return phrases.predict(after: before, maxWords: maxWords)
    }

    /// A code editor or terminal in VS Code and its forks: left to their own completion, and not learned from.
    private func skipsCode(_ snapshot: AutocompleteFieldSnapshot, in app: NSRunningApplication) -> Bool {
        snapshot.isCode && CompletionPreferences.proseOnly.contains(app.bundleIdentifier ?? "")
    }

    private func record(_ snapshot: AutocompleteFieldSnapshot, app bundleID: String?) {
        guard prefs.learn, let bundleID, prefs.app(bundleID).learn else { return }
        let text = snapshot.before + snapshot.after
        // Much shorter text: the field was emptied (message sent) or another field has the focus. Keep what was written.
        if let pendingSample, pendingSample.app != bundleID || text.count < pendingSample.text.count / 2 { commitSample() }
        let key = CompletionFieldKey.make(app: bundleID, site: snapshot.site, placeholder: snapshot.placeholder, windowTitle: snapshot.windowTitle)
        let context = fieldContext.flatMap { $0.key == key ? $0.context : nil }
        if var pending = pendingSample {
            if text.count - pending.text.count > Self.pasteJump { pending.pasted = true }
            pending.text = text
            if let context { pending.context = context }
            pendingSample = pending
        } else {
            pendingSample = PendingSample(app: bundleID, start: text, text: text, context: context)
        }
    }

    private func commitSample() {
        let taken = sampleTaken
        sampleTaken = false
        guard let sample = pendingSample else { return }
        pendingSample = nil
        let text: String
        if taken {
            text = sample.text
        } else {
            // As Cotypist with "Record text even when you accept no suggestion": what the user typed in a field where
            // suggestions came, even when none was taken. Never a paste, nor the text the field held before.
            guard prefs.learnWithoutSuggestion, !sample.pasted, let typed = CompletionSamples.typed(from: sample.start, to: sample.text) else { return }
            text = typed
        }
        let context = sample.context.flatMap { CompletionSamples.contextWords($0.topic(before: "")) }
        if store.addSample(text, app: sample.app, context: context) { applyPersonalization() }
    }

    /// Hands the words the user writes often to the model, and learns the phrases they write again and again.
    func applyPersonalization() {
        phrases = prefs.learn ? CompletionPhrases(samples: store.samples.samples, rejected: store.phraseRejections) : CompletionPhrases()
        frequentPhrases = phrases.frequent()
        let vocabulary = prefs.learn ? store.samples.vocabulary() : [:]
        // Words the user writes again and again are theirs (names, jargon, slang), not typos.
        knownWords = Set(vocabulary.keys.map { $0.lowercased() })
        writingHabit = prefs.learn ? CompletionSpelling.habit(in: store.samples.samples.map(\.text).joined(separator: "\n")) : .init()
        completer?.setPersonalization(words: vocabulary, strength: prefs.learn ? prefs.personalStrength : 0)
    }

    // MARK: Playground

    /// A suggestion for text typed in Settings › Autocomplete › Playground: the same model, options and personal context as in
    /// other apps, without a field, the screen or the clipboard. Nil when no model is chosen or the model did not load.
    /// - Parameter continuing: Right after a whole suggestion was taken (see `CompletionOptions.continuing()`).
    func playgroundCompletion(before: String, continuing: Bool) async -> CompletionPlaygroundResult? {
        guard let model = activeModel else { return nil }
        var input = CompletionContext(before: before)
        input.instructions = prefs.instructions(app: nil, site: nil)
        if prefs.memoryContext { input.facts = facts(input.topic(before: before)) }
        let prompt = builder.build(input)
        var options = CompletionOptions(maxWords: prefs.maxWords, eagerness: prefs.eagerness)
        if continuing { options = options.continuing() }
        options.heal = Self.heals(before)
        options.candidates = suggestionCandidates
        guard let completer = await loadedCompleter(for: model) else { return nil }
        let start = Date()
        let result = await completer.complete(prompt: prompt, options: options, partial: nil)
        scheduleUnload()
        let suggestion = result.flatMap {
            CompletionSuggestion.make(raw: $0.text, before: before, maxWords: options.maxWords, truncated: $0.truncated, unfinished: $0.unfinished)
        }
        return CompletionPlaygroundResult(suggestion: suggestion, raw: result?.text ?? "", prompt: prompt,
                                          milliseconds: Int(Date().timeIntervalSince(start) * 1000))
    }

    /// The Playground typed on: stop the running suggestion at its next token.
    func cancelPlaygroundCompletion() { completer?.cancel() }

    // MARK: Nook's composers

    /// A local model a composer writes with that is not autocomplete's loaded one (`ComposerCompletion.Choice.local`, or
    /// autocomplete's choice while autocomplete is off): loaded on the first suggestion, let go after the same idle time.
    private var composerEngine: (any CompletionEngine)?
    private var composerLoading: (identity: String, task: Task<(any CompletionEngine)?, Never>)?
    private var composerIdle: Task<Void, Never>?
    private var composerEngineRunning: (any CompletionEngine)?

    /// The models on this Mac, for the composer's model choice while autocomplete is off (it scans them itself when on).
    func scanModels() async {
        let folder = AutocompleteStore.modelsFolder
        let found = await Task.detached(priority: .utility) {
            CompletionModelLocator.foundModels() + CompletionModelLocator.nookModels(in: folder)
        }.value
        candidates = found.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        brainModels = EmbeddedModel.shared.autocompleteModels
    }

    /// The local model behind `identity` ("" for autocomplete's own choice); nil when there is none on this Mac.
    func composerSource(_ identity: String) async -> CompletionSource? {
        if identity.isEmpty, let activeModel { return activeModel }
        if candidates.isEmpty, brainModels.isEmpty { await scanModels() }
        return CompletionSource.resolve(stored: identity.isEmpty ? prefs.modelPath : identity, files: candidates,
                                        brainModels: brainModels, preferredBrain: AppSettings.shared.localModel)
    }

    /// A suggestion for a composer's text with a local model: the same options, instructions and memory as in other apps,
    /// with the composer's context (`ComposerCompletion.context`) for the window and the screen. Nil when there is no
    /// model, on battery while autocomplete pauses there, or when the model is not sure.
    func composerSuggestion(_ input: CompletionContext, identity: String) async -> CompletionSuggestion? {
        guard !power.paused, let source = await composerSource(identity), let engine = await composerEngine(for: source) else { return nil }
        let prompt = composerPrompt(input)
        var options = CompletionOptions(maxWords: prefs.maxWords, eagerness: prefs.eagerness)
        options.heal = Self.heals(input.before)
        options.candidates = suggestionCandidates
        composerEngineRunning = engine
        defer { composerEngineRunning = nil }
        let result = await engine.complete(prompt: prompt, options: options, partial: nil)
        return result.flatMap {
            CompletionSuggestion.make(raw: $0.text, before: input.before, after: input.after, maxWords: options.maxWords,
                                      truncated: $0.truncated, unfinished: $0.unfinished)
        }
    }

    /// A newer key in the composer: the running suggestion stops at its next token.
    func cancelComposerSuggestion() { composerEngineRunning?.cancel() }

    /// A composer got the keyboard, or its message was sent: the model is loaded and the prompt (the conversation, the
    /// instructions, the memories) read into its cache now, so the first letter only adds that letter, as autocomplete does
    /// in other apps' fields (`warmFocusedField`). Not while the battery asks to save power.
    func warmComposer(_ input: CompletionContext, identity: String) async {
        guard !power.paused, power.warms, let source = await composerSource(identity),
              let engine = await composerEngine(for: source) else { return }
        engine.warm(prompt: composerPrompt(input))
    }

    /// The memories picked for a composer's conversation, kept while it stays the same (same recipient, same messages) for
    /// at most `contextSeconds`: picked anew on every key, they would change the context and make the model read the whole
    /// conversation again for each letter.
    private var composerFacts: (key: String, made: Date, facts: [String])?

    /// The prompt for a composer's text: the composer's context (`ComposerCompletion.context`) with the instructions and memories
    /// added, its context fixed per conversation so consecutive keys share the model's cache.
    private func composerPrompt(_ input: CompletionContext) -> CompletionPrompt {
        var input = input
        input.instructions = prefs.instructions(app: nil, site: nil)
        if prefs.memoryContext {
            let key = [input.windowTitle ?? "", input.fieldHint ?? "", input.screenText ?? ""].joined(separator: "\u{1F}")
            if let saved = composerFacts, saved.key == key, Date().timeIntervalSince(saved.made) < Self.contextSeconds {
                input.facts = saved.facts
            } else {
                input.facts = facts(input.topic(before: input.before))
                composerFacts = (key, Date(), input.facts)
            }
        }
        return builder.build(input)
    }

    /// Autocomplete's own engine when it runs this model (loaded, or loading it when it is its active model), else one of
    /// the composer's own.
    private func composerEngine(for source: CompletionSource) async -> (any CompletionEngine)? {
        let identity = source.identity
        if let completer, completer.identity == identity { return completer }
        if prefs.enabled, activeModel?.identity == identity { return await loadedCompleter(for: source) }
        defer { scheduleComposerUnload() }
        if let composerEngine, composerEngine.identity == identity { return composerEngine }
        if let composerLoading, composerLoading.identity == identity { return await composerLoading.task.value }
        composerEngine?.cancel()
        composerEngine = nil
        let task = Task { () -> (any CompletionEngine)? in
            switch source {
            case .gguf(let file): return try? await LlamaCompleter.load(path: file.url.path, adapter: nil)
            case .brain(let id, _): return BrainCompleter(modelID: id)
            }
        }
        composerLoading = (identity, task)
        let loaded = await task.value
        if composerLoading?.identity == identity { composerLoading = nil }
        if let loaded { composerEngine = loaded }
        return loaded
    }

    private func scheduleComposerUnload() {
        composerIdle?.cancel()
        composerIdle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.composerEngine?.cancel()
            self.composerEngine = nil
        }
    }

    // MARK: The model

    private func loadedCompleter(for model: CompletionSource) async -> (any CompletionEngine)? {
        let identity = model.identity
        if let completer, completer.identity == identity { return completer }
        let adapter = adapterIdentity(for: model)
        if let loading, loading.identity == identity { return await loading.task.value }
        state = .loading
        let task = Task { () -> (any CompletionEngine)? in
            do {
                let loaded: any CompletionEngine
                switch model {
                case .gguf(let file):
                    // The personal adapter is sealed on disk: opened into a private file for llama.cpp to read, then deleted.
                    let opened = adapter == Self.personalAdapterIdentity ? store.openedAdapter() : nil
                    defer { opened.map { try? FileManager.default.removeItem(at: $0) } }
                    loaded = try await LlamaCompleter.load(path: file.url.path, adapter: opened?.path ?? adapter)
                // The brain's model is loaded by the brain itself, on the first suggestion; nothing to wait for here.
                case .brain(let id, _): loaded = BrainCompleter(modelID: id)
                }
                // Another model was chosen while this one loaded: let it go.
                guard activeModel?.identity == identity else { return nil }
                completer = loaded
                loadedAdapter = adapter
                applyPersonalization()
                state = .ready
                return loaded
            } catch {
                if activeModel?.identity == identity { state = .failed(error.localizedDescription) }
                return nil
            }
        }
        loading = (identity, task)
        let result = await task.value
        if loading?.identity == identity { loading = nil }
        return result
    }

    /// Which adapter the model runs with: a LoRA file chosen in Settings, else the personal adapter trained on this Mac when it
    /// was made for this very file (`CompletionAdapterInfo.fits`), else none.
    private func adapterIdentity(for model: CompletionSource?) -> String {
        if !prefs.loraAdapterPath.isEmpty { return prefs.loraAdapterPath }
        guard prefs.personalAdapter, case .gguf(let file) = model, let info = store.adapter,
              info.fits(file: file.url, size: Self.fileSize(file.url)) else { return "" }
        return Self.personalAdapterIdentity
    }

    private static let personalAdapterIdentity = "personal-adapter"

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: Personal adapter

    /// Why a personal adapter cannot be trained for the model autocomplete runs now; nil when it can.
    enum AdapterObstacle: Equatable {
        case noGGUFModel
        case unsupportedModel
        case memory
        case tooFewExamples(Int)
    }

    /// The GGUF model the adapter would be trained for, with the MLX model to train it on.
    var adapterTarget: (file: URL, base: CompletionAdapterBase.Base)? {
        guard case .gguf(let file) = activeModel, let base = CompletionAdapterBase.base(forModelFile: file.url.lastPathComponent) else { return nil }
        return (file.url, base)
    }

    /// The examples a training would use now: the user's recorded writing, and their own chat messages when allowed.
    func adapterExamples() -> [CompletionAdapter.Example] {
        let threads = prefs.adapterFromChats ? Array(ChatCaptureService.shared.inbox.threads.values) : []
        return CompletionAdapter.examples(threads: threads, samples: store.samples.samples)
    }

    func adapterObstacle(examples: Int) -> AdapterObstacle? {
        guard case .gguf = activeModel else { return .noGGUFModel }
        guard adapterTarget != nil else { return .unsupportedModel }
        guard ProcessInfo.processInfo.physicalMemory >= CompletionAdapterBase.minimumMemory else { return .memory }
        guard examples >= CompletionAdapter.minimumExamples else { return .tooFewExamples(examples) }
        return nil
    }

    func trainAdapter() {
        let examples = adapterExamples()
        guard adapterObstacle(examples: examples.count) == nil, let target = adapterTarget else { return }
        CompletionAdapterTraining.shared.start(model: target.file, size: Self.fileSize(target.file), base: target.base, examples: examples)
    }

    private func scheduleUnload() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.unload()
        }
    }

    private func unload() {
        idleTask?.cancel()
        completer?.cancel()
        completer = nil
    }
}

/// One suggestion in the Playground, with what went into it.
struct CompletionPlaygroundResult {
    var suggestion: CompletionSuggestion?
    /// The model's answer before it was trimmed into a suggestion.
    var raw: String
    var prompt: CompletionPrompt
    var milliseconds: Int
}
