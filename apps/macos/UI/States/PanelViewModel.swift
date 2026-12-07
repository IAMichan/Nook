import SwiftUI
import Combine
import AppKit

/// One Pull request tab of a session's side panel: the pull request it shows, or nil for the list to pick one.
struct SidePullRequestTab: Identifiable, Equatable {
    let id = UUID()
    var request: PullRequestOpenRequest?
}

/// What a session had open in its side and bottom panels when you went to another one (`PanelViewModel.sessionLayouts`).
struct SessionLayout {
    var sideTool: SessionTool
    var sideTabs: [SessionTool]
    var bottomTool: SessionTool
    var bottomTabs: [SessionTool]
    var pullRequestTabs: [SidePullRequestTab]
    var activePullRequest: UUID?
    /// The file its File tab showed.
    var file: FileTarget?
    /// The sub-thread its Sub-thread tab showed.
    var subThread: UUID? = nil

    /// Only the conversation was in view: nothing to bring back.
    var isEmpty: Bool { sideTool == .conversation && sideTabs.isEmpty && bottomTool == .conversation }
}

/// What only the notch itself draws: its state and size, the pointer on it, and the strip under it. Published apart from
/// the rest of `PanelViewModel`, which the main window observes: a card, a notice, the pointer on the notch, or dictation
/// updating its card several times a second redraws the notch, not the whole window as well. Read and written through
/// the view model's properties of the same names.
@MainActor
final class NotchSurface: ObservableObject {
    @Published var state: NotchState = .idle
    @Published var size = CGSize(width: 290, height: 34)
    /// The window the notch is drawn in: room for the largest state, but never more than its screen
    /// (`NotchController.canvas(for:)`); a copy on another screen only rests, so its window is smaller
    /// (`NotchController.mirrorSize`).
    @Published var canvas: CGSize = NotchController.panelSize
    @Published var pointerInside = false
    /// An edge of the open notch is being dragged: the floating notch leaves out its shadow meanwhile, which would
    /// otherwise be blurred again for every step of the drag.
    @Published var resizing = false
    @Published var doneButtonTitle = tr("button.close")
    /// What the confirmation strip says it is about: done (a check), waiting on you, or failed.
    @Published var doneTone: DoneTone = .done
    /// An agent notice in compact size: it stays in the notch's own row instead of a strip under it.
    @Published var doneInline = false
    /// The coding agent the strip is about: its logo marks the strip (`NoticeMark`); nil for any other result.
    @Published var doneAgent: String?
    /// New for every strip under the notch (a result, a suggestion, a moment), so its countdown starts over.
    @Published var noticeStamp = UUID()
    /// How long the strip showing now stays by itself, shown as the ring on its OK; nil while it waits for you (a
    /// task's step with Stop).
    @Published var noticeSeconds: TimeInterval?
}

/// The state of the panel every surface shows (the main window, the notch, sheets): its tab, open sessions, sheets,
/// notices and layout. What only the notch draws lives apart, in `NotchSurface`.
@MainActor
final class PanelViewModel: ObservableObject {
    /// The notch's own shape and strips, published apart (see `NotchSurface`). Written only when they change; the
    /// state and the strip's stamp on every write, as showing the same state again redraws the notch on purpose.
    let surface = NotchSurface()
    private(set) var state: NotchState {
        get { surface.state }
        set { surface.state = newValue }
    }
    private(set) var size: CGSize {
        get { surface.size }
        set { if surface.size != newValue { surface.size = newValue } }
    }
    var canvas: CGSize {
        get { surface.canvas }
        set { if surface.canvas != newValue { surface.canvas = newValue } }
    }
    private(set) var pointerInside: Bool {
        get { surface.pointerInside }
        set { if surface.pointerInside != newValue { surface.pointerInside = newValue } }
    }
    /// A notice that came in while the panel was open: shown in the panel's own bar instead of over it.
    @Published private(set) var panelNotice: PanelNotice?
    /// The page open just before the new-session composer, read once by the composer when it appears.
    var newSessionOrigin: String?
    /// A new session was asked for without a project (⌘N, the new-session buttons, search): the Agents tab shows the
    /// projects to start in and clears this, also when it comes on screen only after the ask.
    @Published var picksProjectForNewSession = false

    /// Starts a new session the way the new-session button does: the project first, then the composer.
    func requestNewSession() {
        picksProjectForNewSession = true
    }
    /// "Add project" asked for in the Agents list: the Agents tab shows `AddProjectPalette` while this is on.
    @Published var addsProject = false
    /// "Add project" opens on the Git URL field instead of the list of sources ("Clone a repository…" in the palette).
    @Published var addsProjectByClone = false
    func requestAddProject(clone: Bool = false) {
        addsProjectByClone = clone
        addsProject = true
    }
    @Published var selectedAgentID: String = UserDefaults.standard.string(forKey: "notch.lastAgentPage") ?? "cc" {
        didSet {
            guard selectedAgentID != oldValue else { return }
            UserDefaults.standard.set(selectedAgentID, forKey: "notch.lastAgentPage")
            // A new session opened from a session starts in that session's project
            // (`NewSessionComposer.openOriginProject`).
            newSessionOrigin = selectedAgentID == "new" ? oldValue : nil
            // Leaving a session counts as having seen what it finished, wherever the switch came from (the ring, a
            // notice, search), also while the Agents tab is not on screen to notice it: otherwise "done" came back on its
            // row until you opened it once more.
            // The only "left" visit: the Agents tab records just the session you open.
            SessionVisits.shared.visit(oldValue)
            if continuingSession {
                // The same conversation under another key: its browser, terminal and other tabs stay as they are.
                continuingSession = false
                sessionLayouts[oldValue] = nil
                if sessionPanelWidths.widths[oldValue] != nil {
                    sessionPanelWidths.move(from: oldValue, to: selectedAgentID)
                    saveSessionPanelWidths()
                }
            } else {
                // The session you left keeps its panels for when you come back; the one you open shows its own, or only
                // its conversation the first time. All in this turn and without animation, so the switch lands as one
                // update; the panel resizes once below instead of once per tool that changes.
                sessionLayouts[oldValue] = currentSessionLayout()
                let layout = sessionLayouts[selectedAgentID]
                restoringLayout = true
                // Quiet: the switch to `selectedAgentID` already told the views, which read these with it. A change
                // announced per panel property made SwiftUI draw the whole panel again for each one, before the next,
                // which held the click that opens a session for most of a second.
                quietPanel = true
                withTransaction(Transaction(animation: nil)) { restoreSessionLayout(layout) }
                quietPanel = false
                restoringLayout = false
            }
            resizeForWorkbench()
        }
    }

    /// The side and bottom panel's properties announce a change as `@Published` ones do (`panelWillChange`), except while
    /// a session switch puts them back together with `selectedAgentID`, which announced the change for all of them.
    private var quietPanel = false

    private func panelWillChange() {
        if !quietPanel { objectWillChange.send() }
    }

    /// Set while `continueSession` moves the open conversation to its new key.
    private var continuingSession = false

    /// Set while a session switch puts back the panels of the session you open: the tools' own resizes wait for the one
    /// the switch does at the end.
    private var restoringLayout = false

    /// Assigns only a new value: a `@Published` write publishes even when nothing changed, and a session switch writes
    /// most panel properties back to what they already are.
    private func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PanelViewModel, Value>, to value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    /// The conversation open under `previous` goes on as `id` (a new session that started, a terminal or earlier session
    /// Nook took over): it keeps the panels it has open instead of opening bare, as another session would. When you went
    /// elsewhere in the meantime, `id` opens like any other session.
    func continueSession(as id: String, from previous: String) {
        guard id != selectedAgentID else { return }
        continuingSession = selectedAgentID == previous
        selectedAgentID = id
    }

    /// The running session last open in the Agents tab, as it last read. When its agent ends it (a hook's `SessionEnd`, the
    /// process quits) it stays open there instead of giving way to another session. Not published: nothing draws it.
    var lastOpenLiveSession: AgentSession?

    /// What the selected session shows in the Agents tab: its conversation, or a terminal or the browser next to it.
    /// A tool that opens gets its own tab in the side panel, and leaves the bottom panel if it was open there.
    var sessionTool: SessionTool = .conversation {
        willSet { panelWillChange() }
        didSet {
            if SessionTool.sideTabs.contains(sessionTool) {
                if !sessionTabs.contains(sessionTool) { sessionTabs.append(sessionTool) }
                if sessionTool == .pullRequest { ensureSidePullRequestTab() }
                take(sessionTool, from: \.bottomTool, tabs: \.bottomTabs)
            }
            if sessionTool != oldValue { resizeForWorkbench() }
            // The keyboard goes back where it was when the side panel closes (`SideFocusReturn`).
            if oldValue == .conversation, sessionTool != .conversation {
                sideFocus.panelOpened()
            } else if oldValue != .conversation, sessionTool == .conversation {
                sideFocus.panelClosed()
            }
        }
    }

    /// What had the keyboard before the side panel opened, to give it back when it closes.
    private let sideFocus = SideFocusReturn()

    /// The tools open as tabs in a session's side panel, in the order you opened them. They stay while the panel is
    /// put away (`toggleSidePanel`), so it opens again on what it showed; with none it opens on the list of tools.
    var sessionTabs: [SessionTool] = [] { willSet { panelWillChange() } }

    /// The sub-thread the side panel's Sub-thread tab shows beside its session (`SubThreadStrip`), nil with none.
    var sideSubThread: UUID? { willSet { panelWillChange() } }

    /// The tools pinned to the front of the tab row (a tab's menu): `SidePanelTabOrder` keeps them there while you drag
    /// the others. Kept while Nook runs, for the side and the bottom panel alike.
    @Published var pinnedTabs: Set<SessionTool> = []

    /// The tab the side panel showed when it was put away.
    private var hiddenSideTool: SessionTool?

    /// Puts a session's side panel away with its tabs, or opens it again on the tab it showed: as the bottom panel does.
    func toggleSidePanel() {
        if sessionTool != .conversation {
            hiddenSideTool = sessionTool
            sessionTool = .conversation
        } else {
            sessionTool = PanelReopening.tab(hidden: hiddenSideTool, tabs: sessionTabs) ?? .picker
        }
    }

    /// Closes a session's side panel and drops all its tabs: another session's panels are about to take its place.
    func closeSidePanel() {
        if sessionTabs.contains(.artifact) { EmbeddedAppStore.shared.closeArtifact() }
        update(\.sessionTool, to: .conversation)
        hiddenSideTool = nil
        update(\.sessionTabs, to: [])
        update(\.sideSubThread, to: nil)
        update(\.sidePullRequestTabs, to: [])
        update(\.activeSidePullRequest, to: nil)
    }

    /// How wide each session's side panel is, by `selectedAgentID`: resizing it in one session leaves the others alone.
    private var sessionPanelWidths = SessionPanelWidths(
        encoded: UserDefaults.standard.dictionary(forKey: PanelViewModel.sessionPanelWidthsKey))
    private static let sessionPanelWidthsKey = "nook.agents.toolWidths"

    /// The width `session`'s side panel was left at, or the usual width when it was never resized.
    func sessionPanelWidth(for session: String) -> Double {
        sessionPanelWidths.width(for: session, fallback: PanelLayout.tool)
    }

    /// Remembers the width `session`'s side panel was dragged to (written once, when the drag ends).
    func setSessionPanelWidth(_ width: Double, for session: String) {
        guard sessionPanelWidths.widths[session] != width else { return }
        objectWillChange.send()
        sessionPanelWidths.set(width, for: session)
        saveSessionPanelWidths()
    }

    private func saveSessionPanelWidths() {
        UserDefaults.standard.set(sessionPanelWidths.encoded, forKey: Self.sessionPanelWidthsKey)
    }

    /// What each session you left had open beside and under its conversation, by `selectedAgentID`, so going to
    /// another session and back brings its browser, terminal and other tabs back where they were. Not kept across
    /// launches.
    private var sessionLayouts: [String: SessionLayout] = [:]

    private func currentSessionLayout() -> SessionLayout? {
        let layout = SessionLayout(
            sideTool: sessionTool, sideTabs: sessionTabs, bottomTool: bottomTool, bottomTabs: bottomTabs,
            pullRequestTabs: sidePullRequestTabs, activePullRequest: activeSidePullRequest,
            file: sessionTabs.contains(.file) ? FileViewerStore.shared.target : nil,
            subThread: sessionTabs.contains(.subThread) ? sideSubThread : nil)
        return layout.isEmpty ? nil : layout
    }

    /// Shows a session's panels as it left them, or only its conversation without `layout`. Each session has its own
    /// browser, which keeps its pages; Nook has one file viewer, so the file it showed loads again when another session
    /// changed it.
    /// An artifact does not come back: it is put away when its session's side panel closes.
    private func restoreSessionLayout(_ layout: SessionLayout?) {
        closeSidePanel()
        guard let layout else {
            update(\.bottomTool, to: .conversation)
            return
        }
        if let file = layout.file, FileViewerStore.shared.target != file { FileViewerStore.shared.open(file) }
        update(\.bottomTabs, to: layout.bottomTabs)
        update(\.bottomTool, to: layout.bottomTool)
        update(\.sessionTabs, to: layout.sideTabs.filter { $0 != .artifact })
        update(\.sidePullRequestTabs, to: layout.pullRequestTabs)
        update(\.activeSidePullRequest, to: layout.activePullRequest)
        update(\.sideSubThread, to: layout.subThread)
        update(\.sessionTool, to: layout.sideTool == .artifact ? (sessionTabs.first ?? .picker) : layout.sideTool)
    }

    /// What the bottom panel under the selected session's conversation shows: nothing (closed), the list of tools, or
    /// a tool, the terminal at first. A tool that opens here gets its own tab, and leaves the side panel.
    var bottomTool: SessionTool = .conversation {
        willSet { panelWillChange() }
        didSet {
            if SessionTool.panelTools.contains(bottomTool) {
                if !bottomTabs.contains(bottomTool) { bottomTabs.append(bottomTool) }
                take(bottomTool, from: \.sessionTool, tabs: \.sessionTabs)
            }
            if bottomTool != oldValue { resizeForWorkbench() }
        }
    }

    /// The tools open as tabs in the bottom panel, like `sessionTabs`; never one that is open in the side panel.
    var bottomTabs: [SessionTool] = (UserDefaults.standard.stringArray(forKey: "nook.agents.bottomTabs") ?? [])
        .compactMap(SessionTool.init(rawValue:)).filter { SessionTool.panelTools.contains($0) } {
        willSet { panelWillChange() }
        didSet { UserDefaults.standard.set(bottomTabs.map(\.rawValue), forKey: "nook.agents.bottomTabs") }
    }

    /// A tool is open in one panel at a time (a terminal or the web view can only be in one place): opening it in one
    /// closes its tab in the other, which then shows its next tab or the list of tools.
    private func take(_ tool: SessionTool, from shown: ReferenceWritableKeyPath<PanelViewModel, SessionTool>,
                      tabs: ReferenceWritableKeyPath<PanelViewModel, [SessionTool]>) {
        guard self[keyPath: tabs].contains(tool) else { return }
        self[keyPath: tabs].removeAll { $0 == tool }
        if self[keyPath: shown] == tool { self[keyPath: shown] = self[keyPath: tabs].first ?? .picker }
    }

    /// A terminal or the browser is open in the Agents tab (beside or under a session): the panel gets the room the old Workspace tab had, and
    /// does not close by itself while you work in it.
    var workbenchOpen: Bool {
        sessionTool != .conversation || bottomTool != .conversation || AgentsPage.tools.contains(selectedAgentID)
    }

    /// An app is open next to the chat ("@open whatsapp"): the chat gets the room for it, and does not close by itself
    /// while you work in the app.
    @Published var embeddedAppOpen = false {
        didSet { if embeddedAppOpen != oldValue { resizeForChatSide() } }
    }

    /// Nook's browser is open next to the chat ("Ask Nook" in the browser): the page you asked about stays in sight
    /// beside the answer. An app opened next to the chat takes its place.
    @Published var browserBesideChat = false {
        didSet { if browserBesideChat != oldValue { resizeForChatSide() } }
    }

    /// The folder of the terminal open next to the chat (a command the chat ran, `run_command`): the same terminal side
    /// panel a session has, so its output stays in sight beside the answer instead of moving you to Agents.
    @Published var terminalBesideChat: String? {
        didSet { if terminalBesideChat != oldValue { resizeForChatSide() } }
    }

    /// What the Chats tab shows next ("@chat Anna"): it takes this once and clears it.
    @Published var chatsFocus: ChatsFocus?

    /// The change the selected session's Changes tab opens on next (a file clicked in a row's card): it takes this once
    /// and clears it.
    @Published var sessionDiffToOpen: TurnDiffSelection?

    /// Files dropped on a session's row in the list: that session's composer takes them once and clears this.
    @Published var filesToAttach: SessionFileDrop?

    /// The Pull request tabs of the side panel: each shows one pull request, or (no request) the list to pick one. A pull
    /// request opened from a link or from the list takes the list tab in view, else a tab of its own, so the ones you
    /// have open stay. Not kept across launches.
    var sidePullRequestTabs: [SidePullRequestTab] = [] { willSet { panelWillChange() } }
    /// The Pull request tab in view while the side panel shows one.
    var activeSidePullRequest: UUID? { willSet { panelWillChange() } }

    /// The pull request in the active Pull request tab, if it shows one.
    var sidePullRequest: PullRequestOpenRequest? { sidePullRequestTabs.first { $0.id == activeSidePullRequest }?.request }

    /// Shows `request` in the side panel's Pull request tabs: in the tab that already has it, else in the list tab in
    /// view, else in a new tab. With nil, shows the list to pick one: the list tab that is open, else a new one.
    func openSidePullRequest(_ request: PullRequestOpenRequest?) {
        if let request {
            let key = request.item.id.lowercased()
            if let index = sidePullRequestTabs.firstIndex(where: { $0.request?.item.id.lowercased() == key }) {
                // A link to a place in it (a comment, a file) goes there in the tab that has it.
                if let focus = request.focus { sidePullRequestTabs[index].request?.focus = focus }
                activeSidePullRequest = sidePullRequestTabs[index].id
            } else if let index = sidePullRequestTabs.firstIndex(where: { $0.id == activeSidePullRequest && $0.request == nil }) {
                sidePullRequestTabs[index].request = request
            } else {
                let tab = SidePullRequestTab(request: request)
                sidePullRequestTabs.append(tab)
                activeSidePullRequest = tab.id
            }
        } else if let list = sidePullRequestTabs.first(where: { $0.request == nil }) {
            activeSidePullRequest = list.id
        } else {
            let tab = SidePullRequestTab(request: nil)
            sidePullRequestTabs.append(tab)
            activeSidePullRequest = tab.id
        }
        sessionTool = .pullRequest
    }

    /// A pull request read again (merged, a new title): its tab shows the new state.
    func updateSidePullRequest(_ request: PullRequestOpenRequest) {
        guard let index = sidePullRequestTabs.firstIndex(where: { $0.id == activeSidePullRequest }) else { return }
        sidePullRequestTabs[index].request = request
    }

    /// The active tab goes back to the list to pick a pull request.
    func showSidePullRequestList() {
        guard let index = sidePullRequestTabs.firstIndex(where: { $0.id == activeSidePullRequest }) else { return }
        sidePullRequestTabs[index].request = nil
    }

    /// Closes one Pull request tab; the one next to it comes into view. False when it was the last one.
    @discardableResult
    func closeSidePullRequest(_ id: UUID) -> Bool {
        guard let index = sidePullRequestTabs.firstIndex(where: { $0.id == id }) else { return !sidePullRequestTabs.isEmpty }
        sidePullRequestTabs.remove(at: index)
        if activeSidePullRequest == id { activeSidePullRequest = sidePullRequestTabs.isEmpty ? nil : sidePullRequestTabs[min(index, sidePullRequestTabs.count - 1)].id }
        return !sidePullRequestTabs.isEmpty
    }

    /// The Pull request tool always has a tab in view: with none open yet it is the list to pick from.
    private func ensureSidePullRequestTab() {
        if sidePullRequestTabs.isEmpty {
            let tab = SidePullRequestTab(request: nil)
            sidePullRequestTabs = [tab]
            activeSidePullRequest = tab.id
        } else if !sidePullRequestTabs.contains(where: { $0.id == activeSidePullRequest }) {
            activeSidePullRequest = sidePullRequestTabs[0].id
        }
    }

    /// Tabs closed in a session's side or bottom panel, for ⇧⌘T (`panel.reopenClosed`); not published, nothing shows it.
    var closedSessionTabs = ClosedTabs<ClosedSessionTab>()

    /// The pull request the Pull requests page opens next (a pull request link clicked in a chat): it takes this once and
    /// clears it.
    @Published var pullRequestToOpen: PullRequestOpenRequest?

    /// Words the session opened next finds in its timeline (a search hit in it): it takes this once and clears it.
    @Published var sessionFind: String?

    /// The message the open conversation with Nook scrolls to next (a search hit in it): it takes this once and clears it.
    @Published var nookChatReveal: UUID?

    /// Something is open next to the chat (an app, the browser or a terminal): the chat gets the room for it.
    var chatSideOpen: Bool { embeddedAppOpen || browserBesideChat || terminalBesideChat != nil }

    private func resizeForChatSide() {
        guard case .panel(let tab) = state, tab == .chat || tab == .nook, sheet == nil else { return }
        withAnimation(NookTheme.swap) { size = layoutSize(for: state) }
        scheduleAutoClose()
    }

    private func resizeForWorkbench() {
        guard !restoringLayout, case .panel(.agents) = state, sheet == nil else { return }
        withAnimation(NookTheme.swap) { size = layoutSize(for: state) }
        scheduleAutoClose()
    }
    private(set) var doneButtonTitle: String {
        get { surface.doneButtonTitle }
        set { if surface.doneButtonTitle != newValue { surface.doneButtonTitle = newValue } }
    }
    private var doneButtonAction: (() -> Void)?
    private(set) var doneTone: DoneTone {
        get { surface.doneTone }
        set { if surface.doneTone != newValue { surface.doneTone = newValue } }
    }
    private(set) var doneInline: Bool {
        get { surface.doneInline }
        set { if surface.doneInline != newValue { surface.doneInline = newValue } }
    }
    private(set) var doneAgent: String? {
        get { surface.doneAgent }
        set { if surface.doneAgent != newValue { surface.doneAgent = newValue } }
    }
    /// The strip's own button does something (View, Open, Stop); without one the strip only has its OK.
    var doneHasAction: Bool { doneButtonAction != nil }
    private(set) var noticeStamp: UUID {
        get { surface.noticeStamp }
        set { surface.noticeStamp = newValue }
    }
    private(set) var noticeSeconds: TimeInterval? {
        get { surface.noticeSeconds }
        set { if surface.noticeSeconds != newValue { surface.noticeSeconds = newValue } }
    }
    /// How long the confirmation strip stays.
    nonisolated static let doneSeconds: TimeInterval = 4.2
    /// The clock of the strip showing now: it holds while the pointer is on the notch, like the ring on its OK.
    private let noticeClock = NoticeClock()
    /// The clock of the notice in the open panel's bar: it holds while the pointer is on the bar.
    private let panelNoticeClock = NoticeClock()
    /// The pointer is on the panel's notice bar: its ring holds.
    @Published private(set) var panelNoticeHeld = false

    /// Width of each side of the notch for a compact agent notice: the left holds the mark and the message, the right
    /// View and OK. Both sides are as wide, so the notch stays centered.
    static func inlineDoneWing(_ message: String) -> CGFloat {
        min(280, max(176, CGFloat(message.count) * 6.4 + 52))
    }

    /// A task open inside the panel (new session, changes, commit…). Resizes the panel to give it room.
    @Published var sheet: PanelSheet? {
        didSet {
            guard sheet != oldValue else { return }
            withAnimation(NookTheme.swap) { size = layoutSize(for: state) }
            scheduleAutoClose()
        }
    }

    /// The tab Nook's main window shows: the same tabs as the panel, with more room (see `WorkspaceView`). Remembered,
    /// so the window opens where you left it.
    @Published var windowTab: PanelTab = PanelViewModel.savedWindowTab {
        didSet { UserDefaults.standard.set(windowTab.rawValue, forKey: "window.lastTab") }
    }

    private nonisolated static var savedWindowTab: PanelTab {
        switch PanelTab(rawValue: UserDefaults.standard.string(forKey: "window.lastTab") ?? "") {
        case .agents: return .agents
        case .inbox: return .inbox
        case .music: return .music
        default: return .chat
        }
    }
    /// A task open in the main window (changes, commit…): the window's counterpart of `sheet`.
    @Published var windowSheet: PanelSheet?

    /// While the main window is open (and the panel is not), the tabs and tasks you ask for open there instead of in the
    /// notch, also when it is behind other windows or minimized: View on a notch card brings the window forward on it.
    var routesToWindow: Bool {
        if case .panel = state { return false }
        return WorkspaceWindowController.shared.isOpen
    }

    /// Whether `tab` is on screen in one place: the open notch (`inWindow` false), the main window while that is in
    /// front, or the tab's own window while that is in front (`ownWindow`). In the notch and the main window the tab
    /// counts as the main tab or beside it in split view. Each place has the tab with what is chosen in it of its own.
    func isShowing(_ tab: PanelTab, inWindow: Bool, ownWindow: Bool = false) -> Bool {
        if ownWindow { return TabWindowController.shared.isKey(tab) }
        let main: PanelTab
        if inWindow {
            if case .panel = state { return false }
            guard WorkspaceWindowController.shared.isKey, windowSheet == nil else { return false }
            main = windowTab
        } else {
            guard case .panel(let open) = state else { return false }
            main = open
        }
        if PanelSplitChoice.same(main, tab) { return true }
        let stored = UserDefaults.standard.string(forKey: PanelSplitChoice.key) ?? ""
        return PanelSplitChoice.side(stored, current: main).map { PanelSplitChoice.same($0, tab) } ?? false
    }

    /// Whether `tab` is in sight anywhere: as the main tab under any of its names (Nook and its chat are one), beside
    /// it in split view, in the open panel or the main window while that is in front, or in a window of its own that is.
    func isInSight(_ tab: PanelTab) -> Bool {
        if TabWindowController.shared.isKey(tab) { return true }
        let main: PanelTab
        if case .panel(let open) = state {
            main = open
        } else if WorkspaceWindowController.shared.isKey && windowSheet == nil {
            main = windowTab
        } else {
            return false
        }
        if PanelSplitChoice.same(main, tab) { return true }
        let stored = UserDefaults.standard.string(forKey: PanelSplitChoice.key) ?? ""
        return PanelSplitChoice.side(stored, current: main).map { PanelSplitChoice.same($0, tab) } ?? false
    }

    /// Whether `tab` is on screen: in the open panel, or in the main window while that is in front.
    func isShowing(_ tab: PanelTab) -> Bool {
        if state == .panel(tab) { return true }
        if case .panel = state { return false }
        return WorkspaceWindowController.shared.isKey && windowTab == tab && windowSheet == nil
    }

    /// Brings the main window forward for a tab or task routed to it.
    private func revealWindow() {
        guard let app else { return }
        WorkspaceWindowController.shared.show(app: app)
    }

    /// The tab you used last: the notch opens there again, unless an agent is waiting for you.
    private(set) var lastTab: PanelTab {
        get { PanelTab(rawValue: UserDefaults.standard.string(forKey: "notch.lastTab") ?? "") ?? .chat }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "notch.lastTab") }
    }

    /// Chat should immediately receive keyboard focus (following a prompt or ⌥⌘ Space), but not on hover.
    var focusChat = false

    /// Set by AppModel; provides access to live data and actions.
    weak var app: AppModel?

    /// Floating mode only: the controller repositions the panel during dragging.
    var onDragMoved: (() -> Void)?
    var onDragEnded: (() -> Void)?
    /// Coordinated multi-screen track announcement.
    var onAnnounce: ((NowPlayingInfo) -> Void)?

    /// While you share your screen or sit in a meeting and chose so (`AppModel+Quiet`): no track announcements,
    /// suggestions or moments of Nook's own.
    var silenced = false
    /// While the notch hides for a share or meeting: cards wait in line, also agent prompts, until it is over.
    var holdsCards = false

    private var callbacks: [String: () -> Void] = [:]
    private var choiceHandlers: [String: ([String]) -> Void] = [:]
    private var pending: [NookCard] = []

    var geometry: NotchGeometry = .placeholder {
        didSet {
            // Set again whenever the screens are looked at: only a change redraws the notch. The views read the
            // geometry itself too (floating, the notch's height), so a new one redraws even when the size stays.
            let fitted = layoutSize(for: state)
            if fitted != size {
                size = fitted
            } else if geometry != oldValue {
                objectWillChange.send()
            }
        }
    }

    /// Opens the panel when hovering over the notch for 0.4 seconds.
    /// Enabled by default; can be disabled via the menu bar.
    var openOnHover: Bool {
        get { UserDefaults.standard.object(forKey: "openOnHover") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "openOnHover") }
    }

    /// Set when a click on another screen closed the panel: Nook follows the pointer there, but must not open again
    /// just because the pointer happens to rest on that screen's notch. Cleared once the pointer is off the notch.
    var holdsHoverOpen = false

    private var doneTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    /// Search everything is open over the panel (set by `PanelView`): Escape then closes it, not the panel.
    var panelSearchOpen = false
    private var autoCloseTask: Task<Void, Never>?

    /// Is a connected agent running or waiting? If so, the notch appears active when idle.
    var agentsActive: Bool { !(app?.activeAgents.isEmpty ?? true) }

    // MARK: States

    /// - `inNotch`: the notch itself asks (hover, a click on it, the menu bar): the panel opens even while the main
    ///   window is in front. Anything else that asks for a tab goes to the main window while that is in front.
    func show(_ new: NotchState, inNotch: Bool = false) {
        doneTask?.cancel()
        noticeClock.cancel()
        NookPresence.shared.noteActivity()
        var target = new
        // The notch has one Nook tab (home and chat in one), Agents, and Music while something plays. Older routes
        // still work: home and shelf land on Nook; connections are managed in Settings.
        if case .panel(let tab) = new {
            switch tab {
            case .nook, .shelf:
                target = .panel(.chat)
            case .connect:
                app?.openSettings(section: .connections)
                target = .panel(.chat)
            default:
                break
            }
        }
        if case .panel(let tab) = target, !inNotch, routesToWindow {
            if tab == .chat { app?.warmUp() }
            // Tasks belong to Agents; another tab means you moved on.
            if tab != .agents { windowSheet = nil }
            // A tab split view already shows beside the window's tab opens there.
            windowTab = PanelSplitChoice.landing(tab, current: windowTab)
            // The strip's View opened it there: the strip has done its job, as it would have in the notch.
            if case .done = state { show(.idle) }
            revealWindow()
            return
        }
        // A tab split view already shows beside the notch's tab (or the tab it opens on) opens there.
        var asked: PanelTab?
        if case .panel(let tab) = target {
            asked = tab
            let current: PanelTab
            if case .panel(let open) = state { current = open } else { current = lastTab }
            target = .panel(PanelSplitChoice.landing(tab, current: current))
        }
        if case .idle = new {
            if !pending.isEmpty, !holdsCards {
                target = .card(pending.removeFirst())
            } else if app?.nowPlaying.current?.isPlaying == true {
                target = .music
            }
        }
        // Only where you can ask something: with the brain on this Mac, warming up loads a model of several gigabytes, and
        // opening the panel for the agents or the music is no reason for that.
        // After the open spring: loading it in the same moment competed with the panel's first frames.
        if let tab = asked, state.kind != "panel", tab == .chat || tab == .nook {
            Task { @MainActor [weak app = self.app] in
                try? await Task.sleep(for: NookTheme.tabSettle)
                app?.warmUp()
            }
        }
        if case .panel(let tab) = target {
            switch tab {
            case .chat, .agents, .inbox, .music: lastTab = tab
            default: break
            }
            // Tasks belong to Agents; another tab means you moved on, also when it opens beside the tab you are on.
            if asked != .agents, sheet != nil { sheet = nil }
        } else if sheet != nil {
            sheet = nil
        }
        let newSize = layoutSize(for: target)
        let growing = newSize.width * newSize.height > size.width * size.height
        let sameKind = state.kind == target.kind
        let animation: Animation = sameKind ? NookTheme.swap : (growing ? NookTheme.open : NookTheme.close)
        withAnimation(animation) {
            state = target
            size = newSize
        }
        scheduleAutoClose()
    }

    /// Automatically collapses the panel after one minute without mouse activity.
    private func scheduleAutoClose() {
        autoCloseTask?.cancel()
        guard case .panel(let openTab) = state, !pointerInside, sheet == nil, !(openTab == .agents && workbenchOpen),
              !((openTab == .chat || openTab == .nook) && chatSideOpen) else { return }
        autoCloseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, let self, !self.pointerInside, self.sheet == nil, case .panel(let tab) = self.state else { return }
            // Typing in the panel (a field has the keyboard) is activity too: wait another minute.
            if let key = NSApp.keyWindow as? NotchPanel, key.firstResponder is NSText {
                self.scheduleAutoClose()
                return
            }
            // Chat does not auto-collapse during a conversation; retry later.
            if (tab == .nook || tab == .chat), self.app?.chat.isRecentlyActive == true {
                self.scheduleAutoClose()
                return
            }
            self.show(.idle)
        }
    }

    // MARK: External cards

    /// An agent prompt: takes priority over the panel and regular cards (which return to the queue).
    /// If such a prompt is already shown, this queues behind it, ahead of regular cards.
    /// - `keepPanel`: an open panel stays: the prompt waits in line (it shows as a card once the panel closes) and the
    ///   panel asks it in a compact bar of its own (see `PanelApprovalBar`), so it does not take over the whole notch.
    /// - `evenWhenHeld`: shows during a meeting or while sharing too, where cards otherwise wait (a task Nook carries out
    ///   waits on this answer).
    func presentUrgent(_ card: NookCard, keepPanel: Bool = false, evenWhenHeld: Bool = false) {
        var urgent = card
        urgent.urgent = true
        let firstNormal = pending.firstIndex { !$0.urgent } ?? pending.count
        if holdsCards, !evenWhenHeld {
            pending.insert(urgent, at: firstNormal)
            return
        }
        switch state {
        case .card(let current) where current.urgent:
            pending.insert(urgent, at: firstNormal)
        case .panel where keepPanel:
            pending.insert(urgent, at: firstNormal)
        case .card(let current):
            pending.insert(current, at: firstNormal)
            show(.card(urgent))
        default:
            show(.card(urgent))
        }
    }

    /// Drops the cards that waited in line, except the questions that still wait on an answer (`urgent`).
    func dropHeldCards() {
        pending.removeAll { !$0.urgent }
    }

    /// Removes a card from the queue only, not from view.
    func removePending(id: String) {
        pending.removeAll { $0.id == id }
    }

    /// Displays a card immediately if Nook is idle, otherwise enqueues it.
    func present(_ card: NookCard) {
        if holdsCards {
            pending.append(card)
            return
        }
        switch state {
        case .idle, .music, .track, .done, .nudge, .moment:
            show(.card(card))
        default:
            pending.append(card)
        }
    }

    func register(_ id: String, _ action: @escaping () -> Void) {
        callbacks[id] = action
    }

    /// For cards with options (`CardDetail.choices`): handler receives the selected labels.
    func registerChoice(_ id: String, _ handler: @escaping ([String]) -> Void) {
        choiceHandlers[id] = handler
    }

    func choose(_ id: String, _ labels: [String]) {
        guard let handler = choiceHandlers.removeValue(forKey: id) else { return }
        handler(labels)
    }

    /// Is this card the one on screen now?
    func isShowing(card id: String) -> Bool {
        if case .card(let current) = state { return current.id == id }
        return false
    }

    /// The ids of the cards on screen or waiting in line that start with `prefix`.
    func cardIDs(prefix: String) -> [String] {
        var ids = pending.map(\.id).filter { $0.hasPrefix(prefix) }
        if case .card(let current) = state, current.id.hasPrefix(prefix) { ids.insert(current.id, at: 0) }
        return ids
    }

    /// Is this card currently visible or queued?
    func hasCard(id: String) -> Bool {
        if case .card(let current) = state, current.id == id { return true }
        return pending.contains { $0.id == id }
    }

    /// Updates the currently visible card in-place (same dimensions, avoiding animation), e.g. while speaking. A card
    /// still waiting in line is replaced too, so it comes up with what is true then, not with what it said when it came.
    /// The card with this id, on screen or waiting its turn.
    func card(id: String) -> NookCard? {
        if case .card(let current) = state, current.id == id { return current }
        return pending.first { $0.id == id }
    }

    func updateCard(_ card: NookCard) {
        if let index = pending.firstIndex(where: { $0.id == card.id }) { pending[index] = card }
        guard case .card(let current) = state, current.id == card.id else { return }
        state = .card(card)
        // The card can grow (a chat whose history just arrived): the notch follows its new height.
        if card.contentHeight != current.contentHeight {
            withAnimation(NookTheme.swap) { size = layoutSize(for: state) }
        }
    }

    /// A compact card's field wraps a long message onto more lines: the notch grows with it and shrinks back once the
    /// text is shorter again, never below the height the card asked for.
    func fitCompactCard(id: String, height: CGFloat) {
        guard case .card(var card) = state, card.id == id, card.compact else { return }
        let base = card.compactBaseHeight ?? card.contentHeight
        let fitted = max(base, ceil(height) + 6)
        guard abs(fitted - card.contentHeight) >= 1 else { return }
        card.compactBaseHeight = base
        card.contentHeight = fitted
        updateCard(card)
    }

    /// Dismisses a card, whether currently visible or queued.
    func dismissCard(id: String) {
        pending.removeAll { $0.id == id }
        if case .card(let current) = state, current.id == id { show(.idle) }
    }

    func showScene(_ scene: DemoScene) {
        switch scene {
        case .idle: show(.idle)
        case .music: show(.music)
        case .today: show(.panel(.nook))
        case .agents: show(.panel(.agents))
        case .suggestion: show(.card(DemoContent.card(for: .suggestion)))
        case .reminder: show(.card(DemoContent.card(for: .reminder)))
        case .listening: show(.card(DemoContent.card(for: .listening)))
        case .plan: show(.card(DemoContent.card(for: .plan)))
        case .approval: show(.card(DemoContent.card(for: .approval)))
        }
    }

    func perform(_ action: CardAction) {
        switch action.outcome {
        case .done(let message): finish(message)
        case .show(let scene): show(.card(DemoContent.card(for: scene)))
        case .dismiss: show(.idle)
        case .callback(let id, let message):
            let base = id.split(separator: "#").first.map(String.init) ?? id
            let action = callbacks[id]
            for key in callbacks.keys where key.hasPrefix(base) { callbacks[key] = nil }
            action?()
            if message.isEmpty {
                // The action may have already presented a new card; preserve it.
                if case .card(let shown) = state, shown.id.hasPrefix(base) { show(.idle) }
            } else {
                finish(message)
            }
        }
    }

    /// Displays a brief confirmation and returns to idle after `seconds` with the pointer off the notch; its OK closes
    /// it at once. `button` and `action` add the strip's own button next to the OK (View, Open). `inline`: an agent
    /// notice that stays in the notch's own row when compact.
    func finish(_ message: String, button: String = tr("button.close"), tone: DoneTone = .done, inline: Bool = false,
                agent: String? = nil, seconds: TimeInterval = PanelViewModel.doneSeconds, action: (() -> Void)? = nil) {
        doneButtonTitle = button
        doneButtonAction = action
        doneTone = tone
        doneInline = inline
        if doneAgent != agent { doneAgent = agent }
        show(.done(message))
        runNotice(seconds) { [weak self] in
            guard let self, case .done(let shown) = self.state, shown == message else { return }
            self.show(.idle)
        }
    }

    /// Starts the strip's clock (and with a new stamp, the ring on its OK): it holds while the pointer is on the notch.
    private func runNotice(_ seconds: TimeInterval, holds: Bool = true, expire: @escaping () -> Void) {
        noticeSeconds = seconds
        noticeStamp = UUID()
        noticeClock.start(seconds, held: holds && pointerInside, expire: expire)
    }

    /// The strip's OK: it goes at once, as it would have when its countdown ran out.
    func acknowledgeNotice() {
        if toastOnStrip { ToastCenter.shared.dismiss() }
        show(.idle)
    }

    /// A task Nook works on by itself (`AppModel+Takeover`): its current step in the slim strip under the notch, with
    /// Stop, until `endWork`. Never over a card, a question or the open panel; the next step shows again once they close.
    func showWork(_ line: String, stop: @escaping () -> Void) {
        switch state {
        case .idle, .music, .track, .done, .nudge, .moment: break
        default: return
        }
        doneButtonTitle = tr("takeover.stop")
        doneButtonAction = stop
        doneTone = .waiting
        doneInline = false
        if doneAgent != nil { doneAgent = nil }
        if case .done(let shown) = state, shown == line { return }
        show(.done(line))
        // The step stays until the next one or `endWork`: no countdown, Stop decides.
        noticeSeconds = nil
        noticeStamp = UUID()
    }

    /// The task is over: the strip goes (a card or the panel that is open stays).
    func endWork() {
        doneButtonAction = nil
        if case .done = state { show(.idle) }
    }

    /// A toast while no panel or window is open to show it (`ToastCenter.notchFallback`): the same result in the
    /// confirmation strip. Only over a resting notch or another confirmation, never over a card, a question or a
    /// suggestion that waits for you; false when it was left out.
    func showToast(_ toast: NookToast) -> Bool {
        switch state {
        case .idle, .music, .track, .done: break
        default: return false
        }
        if let action = toast.action {
            finish(toast.title, button: action.title, tone: toast.kind.doneTone, seconds: toast.duration) { [weak self] in
                // The toast closes with its action, as the button on a panel's toast does.
                if self?.toastOnStrip == true { ToastCenter.shared.dismiss() }
                self?.show(.idle)
                action.perform()
            }
        } else {
            finish(toast.title, tone: toast.kind.doneTone, seconds: toast.duration)
        }
        toastStripMessage = toast.title
        return true
    }

    /// The title of the toast the confirmation strip shows for `ToastCenter`, so the strip's hover and OK reach the toast.
    private var toastStripMessage: String?

    /// The strip shows a toast now.
    private var toastOnStrip: Bool {
        if case .done(let shown) = state, let message = toastStripMessage { return shown == message }
        return false
    }

    /// A notice Nook gives by himself (not in reply to what you just did): like `finish`, but an open panel stays and
    /// shows it in a compact bar (see `PanelApprovalBar`) instead of being replaced and then closed.
    func notify(_ message: String, button: String = tr("button.close"), action: (() -> Void)? = nil) {
        guard case .panel = state else {
            finish(message, button: button, action: action)
            return
        }
        let notice = PanelNotice(message: message, button: button, action: action)
        withAnimation(NookTheme.reveal) { panelNotice = notice }
        panelNoticeHeld = false
        panelNoticeClock.start(notice.seconds) { [weak self] in
            if self?.panelNotice?.id == notice.id { withAnimation(NookTheme.reveal) { self?.panelNotice = nil } }
        }
    }

    func dismissPanelNotice() {
        panelNoticeClock.cancel()
        panelNoticeHeld = false
        withAnimation(NookTheme.reveal) { panelNotice = nil }
    }

    /// The pointer is on the panel's notice bar: its clock and ring hold, and run out the rest once it leaves.
    func holdPanelNotice(_ held: Bool) {
        guard panelNotice != nil, held != panelNoticeHeld else { return }
        panelNoticeHeld = held
        if held { panelNoticeClock.hold() } else { panelNoticeClock.resume() }
    }

    /// A new track: notch expands briefly showing current playback. Only when idle, never over a card or panel.
    func announce(_ info: NowPlayingInfo) {
        guard !silenced else { return }
        if let onAnnounce {
            onAnnounce(info)
            return
        }
        guard state.isResting else { return }
        show(.track(title: info.title, artist: info.artist))
        doneTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, case .track = self.state else { return }
            self.show(.idle)
        }
    }

    /// Whether a suggestion may show now: the notch rests, nothing waits in line, Nook is not quiet and you are not
    /// reaching for the notch.
    var nudgeFits: Bool { state.isResting && pending.isEmpty && !silenced && !reachingForNotch }

    /// A suggestion from Nook next to the notch. Idle only: never over a card, panel, or agent prompt.
    /// Dismisses automatically after a timeout (saved to Today).
    @discardableResult
    func offerNudge(_ line: String, card: NookCard, for seconds: Double = 14) -> Bool {
        guard nudgeFits else { return false }
        show(.nudge(line, card))
        runNotice(seconds) { [weak self] in
            guard let self, case .nudge(_, let shown) = self.state, shown.id == card.id else { return }
            self.show(.idle)
        }
        return true
    }

    /// A moment Nook shares by himself, below the notch. Like a nudge: only while resting, never over a card, a panel
    /// or something waiting in line; it goes away by itself.
    @discardableResult
    func offerMoment(_ moment: NookMoment) -> Bool {
        guard state.isResting, pending.isEmpty, !silenced, !reachingForNotch else { return false }
        show(.moment(moment))
        dismissMoment(moment.id, after: moment.seconds)
        return true
    }

    /// Shows another moment in place of the one showing now (the next step of the same moment, like breathing along).
    func replaceMoment(_ moment: NookMoment) {
        guard case .moment = state else { return }
        show(.moment(moment))
        dismissMoment(moment.id, after: moment.seconds)
    }

    /// Back to idle after `seconds` with the pointer off the notch, if this moment is still showing. Breathing along
    /// keeps going for its full length, wherever the pointer is.
    func dismissMoment(_ id: String, after seconds: Double) {
        let breathing: Bool
        if case .moment(let shown) = state { breathing = shown.mood == .breathe } else { breathing = false }
        runNotice(max(0, seconds), holds: !breathing) { [weak self] in
            guard let self, case .moment(let shown) = self.state, shown.id == id else { return }
            self.show(.idle)
        }
    }

    /// Whether the strip's clock holds while the pointer is on the notch (not while breathing along).
    var noticeHolds: Bool {
        if case .moment(let moment) = state { return moment.mood != .breathe }
        return true
    }

    /// The pointer is on the notch: you are about to open it. A nudge or moment showing up now would take the place of
    /// the panel you asked for (hover-to-open only opens while resting) and leave the notch stuck on a strip you never
    /// meant to open, so Nook keeps it to himself and offers it again on a later look.
    private var reachingForNotch: Bool { pointerInside }

    /// Expands the short summary into the full card.
    func openNudge() {
        guard case .nudge(_, let card) = state else { return }
        show(.card(card))
    }

    /// Button on the right of the confirmation strip.
    func doneButtonPressed() {
        let action = doneButtonAction
        if let action {
            action()
        } else {
            if toastOnStrip { ToastCenter.shared.dismiss() }
            show(.idle)
        }
    }

    func startListening() {
        if let app { app.toggleVoice() } else { show(.card(DemoContent.card(for: .listening))) }
    }

    // MARK: Mouse

    func pointerChanged(inside: Bool) {
        guard inside != pointerInside else { return }
        pointerInside = inside
        hoverTask?.cancel()
        if inside, state.isResting { NookPresence.shared.pointerEntered() } else { NookPresence.shared.noteActivity() }
        scheduleAutoClose()
        // A strip under the notch (a result, a suggestion, a moment) stays while you read it: its clock and the ring
        // on its OK hold, and run out the rest once you move away.
        switch state {
        case .done, .nudge, .moment:
            guard noticeHolds else { return }
            if inside { noticeClock.hold() } else { noticeClock.resume() }
            // A toast on the strip holds its own time too, so the two run out together.
            if toastOnStrip { ToastCenter.shared.setPaused(inside) }
            return
        default:
            break
        }
        guard openOnHover, inside, state.isResting, !holdsHoverOpen else { return }
        // If an agent is running, hover opens a little faster. Long enough that passing the notch on the way to the menu
        // bar does not open it; any longer and every open felt slow before it had even started.
        scheduleHoverOpen()
    }

    /// Waits for the pointer to rest on the notch, then opens the panel.
    private func scheduleHoverOpen() {
        hoverTask?.cancel()
        let working = agentsActive
        hoverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: working ? 140_000_000 : 260_000_000)
            guard !Task.isCancelled, let self else { return }
            self.hoverTask = nil
            if self.pointerInside, self.state.isResting { self.show(.panel(self.homeTab()), inNotch: true) }
        }
    }

    /// The pointer moved while it is on the notch: a pending hover-open starts its wait again, so sweeping across the
    /// top edge opens nothing and only a pointer at rest does.
    func pointerMovedInside() {
        guard hoverTask != nil, openOnHover, pointerInside, state.isResting, !holdsHoverOpen else { return }
        scheduleHoverOpen()
    }

    /// Clicking the notch opens the panel immediately, without hover delay.
    func openPanel() {
        hoverTask?.cancel()
        show(.panel(homeTab()), inNotch: true)
    }

    /// Where the panel opens: on the Agents tab while an agent waits for you, otherwise at the tab you used last. The
    /// session you had open stays open: only you switch to another agent, the waiting one is marked in the list.
    private func homeTab() -> PanelTab {
        if app?.activeAgents.contains(where: { $0.status == .waiting || $0.approvalID != nil }) == true {
            return .agents
        }
        // Music only exists while a player is open.
        if lastTab == .music, app?.nowPlaying.current == nil { return .chat }
        return lastTab
    }

    /// Where the main window opens: on the Agents tab while an agent waits for you, otherwise at the tab it showed last
    /// (Music only while a player is open). Like the notch, it keeps the session you had open.
    func prepareWindow() {
        if app?.activeAgents.contains(where: { $0.status == .waiting || $0.approvalID != nil }) == true {
            windowSheet = nil
            windowTab = .agents
        } else if windowTab == .music, app?.nowPlaying.current == nil {
            windowTab = .chat
        }
    }

    /// Opens a task inside the notch (new session, changes, commit…), on the Agents tab; in the main window while that is
    /// open.
    func open(_ sheet: PanelSheet) {
        if routesToWindow {
            windowTab = .agents
            windowSheet = sheet
            revealWindow()
            return
        }
        if state != .panel(.agents) { show(.panel(.agents)) }
        self.sheet = sheet
    }

    /// Clicking outside the notch closes the panel and the Double Tap field. Other cards remain until an option is
    /// selected, and an open task (a form you are filling in) stays until you close it yourself.
    func clickedOutside() {
        // A folder picker opened from the notch is not "outside": keep the panel while it is up.
        guard sheet == nil, NSApp.modalWindow == nil else { return }
        switch state {
        case .panel: show(.idle)
        // The Double Tap field only asks; a click elsewhere means it is not needed, as Escape or its cross would.
        case .card(let card) where card.compact: perform(card.escape ?? card.primary)
        default: break
        }
    }

    // MARK: Dimensions

    func layoutSize(for state: NotchState) -> CGSize {
        let nw = geometry.notchWidth
        let nh = geometry.notchHeight
        // Floating and idle: just Nook itself, no bar around it.
        if geometry.isFloating, state.isResting {
            return CGSize(width: Self.floatingOrbSide, height: Self.floatingOrbSide)
        }
        switch state {
        case .idle:
            if app?.settings.hideWhenIdle == true, !geometry.isFloating, !agentsActive, !(app?.chat.anyBusy ?? false) {
                // The physical notch area; without a notch, a thin hover trigger strip at the top.
                return CGSize(width: nw, height: geometry.hasNotch ? nh : 5)
            }
            // Wings wide enough for Nook's ring beside the physical notch, without it running under the notch.
            return CGSize(width: nw + 76, height: nh)
        case .music:
            return CGSize(width: nw + 92, height: nh)
        case .track(let title, let artist):
            // Compact, balanced expansion: Nook & artwork on left, title & equalizer on right.
            let textLen = max(CGFloat(title.count) * 6.2, CGFloat(artist.count) * 5.4)
            let wing = min(175, max(115, textLen + 46))
            return CGSize(width: nw + 2 * wing, height: nh)
        case .done(let message) where doneInline && geometry.hasNotch && !geometry.isFloating:
            // An agent notice in compact size stays in the notch's own row: the notch only grows wider.
            return CGSize(width: nw + 2 * Self.inlineDoneWing(message), height: nh)
        case .done:
            return CGSize(width: max(440, nw + 240), height: nh + 40)
        case .nudge:
            return CGSize(width: max(500, nw + 300), height: nh + 40)
        case .moment:
            return CGSize(width: max(500, nw + 300), height: nh + 40)
        case .card(let card) where card.resizable:
            return NotchResize.size(base: cardBase(card), extra: cardExtra, maximum: panelMaximum)
        case .card(let card):
            return cardBase(card)
        case .panel(let tab):
            return NotchResize.size(base: panelBase(tab), extra: panelExtra, maximum: panelMaximum)
        }
    }

    /// The size a card asks for: its content below the notch, with the margins around it.
    /// Its width follows the look you chose in Settings: wider with larger text (density) and with the large panel.
    private func cardBase(_ card: NookCard) -> CGSize {
        CGSize(width: Self.cardWidth(compact: card.compact, textScale: CGFloat(NookTheme.density.textScale),
                                     large: AppSettings.shared.panelLarge),
               height: geometry.notchHeight + 14 + 22 + card.contentHeight)   // spacing below notch and bottom margin
    }

    /// A card's width: 520 for a compact card (the Double Tap field), 600 for the others, at the default density and
    /// panel size; scaled with the text, and a step wider with the large panel.
    static func cardWidth(compact: Bool, textScale: CGFloat, large: Bool) -> CGFloat {
        let base: CGFloat = compact ? 520 : 600
        return ((base * textScale) / 2).rounded() * 2 + (large ? 80 : 0)
    }

    /// The size a tab of the open panel starts at, before your own resize.
    private func panelBase(_ tab: PanelTab) -> CGSize {
        let nh = geometry.notchHeight
        let chrome = nh + 14 + 22   // spacing below notch and bottom margin
        let big = AppSettings.shared.panelLarge
        if sheet != nil {
            // A task in the notch gets room to breathe, whatever the size setting.
            return CGSize(width: 1040, height: min(chrome + 640, canvas.height))
        }
        switch tab {
        case .nook where chatSideOpen, .chat where chatSideOpen:
            return CGSize(width: 1240, height: min(chrome + 680, canvas.height))
        case .nook: return CGSize(width: 780, height: min(chrome + 440, canvas.height))
        case .chat: return CGSize(width: big ? 1120 : 860, height: min(chrome + (big ? 640 : 440), canvas.height))
        case .agents where workbenchOpen:
            return CGSize(width: big ? 1180 : 1000, height: min(chrome + (big ? 660 : 480), canvas.height))
        case .agents: return CGSize(width: big ? 1120 : 860, height: min(chrome + (big ? 620 : 440), canvas.height))
        case .inbox: return CGSize(width: big ? 1120 : 860, height: min(chrome + (big ? 620 : 460), canvas.height))
        case .music: return CGSize(width: big ? 940 : 800, height: min(chrome + (big ? 470 : 380), canvas.height))
        case .shelf: return CGSize(width: 640, height: chrome + 180)
        case .connect: return CGSize(width: 820, height: chrome + 330)
        }
    }

    // MARK: Resizing the open panel

    /// Your own size for the open panel, on top of what each tab starts at: drag its sides or bottom corners, double-click
    /// one to go back. Remembered.
    private var panelExtra = NotchResize.load()
    /// The same for a card with a conversation (WhatsApp), on top of the height its messages ask for.
    private var cardExtra = NotchResize.load(key: NotchResize.cardDefaultsKey)
    /// The extra size and the pointer (screen coordinates) when the drag started.
    private var resizeStart: (extra: CGSize, mouse: NSPoint)?
    /// While you drag an edge the pointer counts as over the notch, also when it runs ahead of the edge for a moment.
    private(set) var resizing: Bool {
        get { surface.resizing }
        set { if surface.resizing != newValue { surface.resizing = newValue } }
    }

    /// The open panel and a card with a conversation show handles to drag them larger.
    var isResizable: Bool {
        switch state {
        case .panel: return true
        case .card(let card): return card.resizable
        default: return false
        }
    }

    /// As large as the panel window and the screen allow.
    private var panelMaximum: CGSize {
        let screen = geometry.screenFrame.size
        let width = NotchController.panelSize.width - 40
        let height = canvas.height
        return CGSize(width: screen.width > 0 ? min(width, screen.width - 40) : width,
                      height: screen.height > 0 ? min(height, screen.height - 40) : height)
    }

    /// Measured from the pointer on the screen, not in the window: a floating notch held inside its screen moves its
    /// window while it grows, and a translation in window coordinates then ran away from the pointer and back.
    /// `translation`: the gesture's own (window points, y down), only used to find where the drag started on the screen.
    func resize(_ edge: NotchResize.Edge, translation gesture: CGSize) {
        let base: CGSize
        let card: Bool
        switch state {
        case .panel(let tab):
            base = panelBase(tab)
            card = false
        case .card(let shown) where shown.resizable:
            base = cardBase(shown)
            card = true
        default: return
        }
        resizing = true
        autoCloseTask?.cancel()
        let mouse = NSEvent.mouseLocation
        // The first change comes after the pointer already moved a little: the drag started where it was then. The
        // window has not moved yet, so the gesture's translation still holds on the screen.
        let start = resizeStart ?? (extra: card ? cardExtra : panelExtra,
                                    mouse: NSPoint(x: mouse.x - gesture.width, y: mouse.y + gesture.height))
        resizeStart = start
        // At most once per frame of the screen, as the drag lines in the panel (`PanelDrag`): the pointer is read when the
        // step runs, so the newest position is the one that counts.
        PanelDrag.frame { [weak self] in
            guard let self, self.resizing else { return }
            // Screen points with y down, as `NotchResize` takes them.
            let mouse = NSEvent.mouseLocation
            let translation = CGSize(width: mouse.x - start.mouse.x, height: start.mouse.y - mouse.y)
            let extra = NotchResize.clamped(NotchResize.dragged(edge, from: start.extra, translation: translation),
                                            base: base, maximum: self.panelMaximum)
            if card { self.cardExtra = extra } else { self.panelExtra = extra }
            // Follows the pointer: no animation. Held against a limit, the size stays put and the notch need not redraw.
            let fitted = self.layoutSize(for: self.state)
            if fitted != self.size { self.size = fitted }
        }
    }

    func endResize() {
        // The last step still waiting counts before the size is saved.
        PanelDrag.flushFrame()
        resizing = false
        resizeStart = nil
        NotchResize.save(panelExtra)
        NotchResize.save(cardExtra, key: NotchResize.cardDefaultsKey)
        scheduleAutoClose()
    }

    func resetPanelSize() {
        if case .card = state {
            cardExtra = .zero
            NotchResize.save(cardExtra, key: NotchResize.cardDefaultsKey)
        } else {
            panelExtra = .zero
            NotchResize.save(panelExtra)
        }
        withAnimation(NookTheme.swap) { size = layoutSize(for: state) }
    }

    /// Floating and idle: the area around Nook (the orb plus room for its glow and a badge).
    static let floatingOrbSide: CGFloat = 44

    /// Floating and idle: no black shape, just Nook.
    var isBareOrb: Bool { geometry.isFloating && state.isResting }

    var cornerRadius: CGFloat {
        switch state {
        case .idle: return geometry.isFloating ? Self.floatingOrbSide / 2 : 14
        case .music, .track: return geometry.isFloating ? Self.floatingOrbSide / 2 : 16
        case .done, .nudge, .moment: return 16
        case .card: return 30
        case .panel: return 32
        }
    }

    /// Nook's mood when expanded.
    func mood(for panelTab: PanelTab) -> NookMood {
        switch panelTab {
        case .agents:
            let sessions = app?.agentSessions ?? DemoContent.agents
            let session = sessions.first { $0.id == selectedAgentID } ?? sessions.first
            switch session?.status {
            case .waiting: return .waiting
            case .failed: return .worry
            case .running: return .think
            default: return .rest
            }
        case .connect:
            return (app?.connectors.needingAttention.isEmpty ?? true) ? .rest : .waiting
        case .nook, .chat: return (app?.chat.anyBusy ?? false) ? .think : .rest
        case .inbox: return ChatsTab.unread > 0 ? .remind : .rest
        case .music, .shelf: return .rest
        }
    }
}

/// A notice shown in the open panel's bar; see `PanelViewModel.notify`.
struct PanelNotice: Identifiable {
    let id = UUID()
    let message: String
    let button: String
    let action: (() -> Void)?
    /// How long it stays while the pointer is off it, shown as the ring on its OK.
    var seconds: TimeInterval = 8
}

/// The mark before a confirmation strip's message.
enum DoneTone: Equatable {
    case done, waiting, failed

    var symbol: String {
        switch self {
        case .done: return "checkmark"
        case .waiting: return "ellipsis.bubble.fill"
        case .failed: return "exclamationmark"
        }
    }

    var color: Color {
        switch self {
        case .done: return NookTheme.mint
        case .waiting: return NookTheme.amber
        case .failed: return NookTheme.coral
        }
    }

    var mood: NookMood {
        switch self {
        case .done: return .done
        case .waiting: return .waiting
        case .failed: return .worry
        }
    }
}

/// Files dropped on a session's row, on their way to its composer (`AgentRunPanel` takes them).
struct SessionFileDrop: Equatable {
    var id = UUID()
    /// The run id of the session.
    var session: UUID
    var urls: [URL]
}
