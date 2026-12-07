import AppKit
import Carbon
import SwiftUI

/// ⇧⌘K in the Agents tab (⌘K searches everything): one field to jump to a session or run an action, in groups: the
/// sessions you open often and lately, what you can do with the open session (pin, settle, snooze, rename, fork, copy,
/// the diff, stop), getting around (new session, a new session in a project, back and forward, the pages and panels) and
/// Settings (with the appearance and the theme). Each command shows its key (`Keybindings`, your own keys too). Typing filters, `>` first leaves only the
/// actions; ↑/↓ move, Return runs, Esc closes (or goes back from a list it stepped into).
struct AgentCommandPalette: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var viewModel: PanelViewModel
    /// The rows of the Agents list, running and earlier.
    let sessions: [AgentListItem]
    /// The session that is open, if one is.
    let current: AgentListItem?
    let close: () -> Void
    /// Opened by the new-session button: it shows the projects to start in right away, and Esc closes it.
    let startsInProjects: Bool

    @State private var query = ""
    @State private var index = 0
    /// A step into a list in place of the commands: "New session in…" lists the projects, "Change appearance…" System,
    /// Light and Dark, "Change theme…" the themes.
    @State private var sublist: Sublist?
    @FocusState private var focused: Bool

    init(viewModel: PanelViewModel, sessions: [AgentListItem], current: AgentListItem?, startsInProjects: Bool = false,
         close: @escaping () -> Void) {
        self.viewModel = viewModel
        self.sessions = sessions
        self.current = current
        self.startsInProjects = startsInProjects
        self.close = close
        _sublist = State(initialValue: startsInProjects ? .projects : nil)
    }

    private enum Sublist {
        case projects, appearance, theme

        var placeholder: String {
            switch self {
            case .projects: return tr("palette.projects.placeholder")
            case .appearance: return tr("palette.appearance.placeholder")
            case .theme: return tr("palette.theme.placeholder")
            }
        }

        var emptyNote: String {
            switch self {
            case .projects: return tr("palette.projects.none")
            case .appearance, .theme: return tr("palette.none")
            }
        }
    }

    private enum Group: String, CaseIterable {
        case recent, session, navigation, settings, projects, appearance, theme

        var title: String { tr("palette.group." + rawValue) }
    }

    private struct Entry: Identifiable {
        let id: String
        let group: Group
        let symbol: String
        let title: String
        var detail = ""
        /// The keybinding command it stands for, whose key it shows.
        var command: String? = nil
        /// A session Nook runs, by its run id: the row drags onto a composer as that session's chip (`SessionLinkDrag`).
        var dragSession: String? = nil
        /// A key of its own in this list (⌘1…⌘9 on the projects), shown where a command's key would be.
        var keyHint: String? = nil
        /// A project's folder: the row shows the project's icon (yours, else its favicon or app icon) for the symbol.
        var project: String? = nil
        /// Stays in a footer under the list, out of the scroll and the filter ("No project" and "New project…" under the projects).
        var pinned = false
        /// Runs it; true keeps the palette open (a step into a list).
        let run: () -> Bool
    }

    // MARK: Entries

    private var entries: [Entry] {
        let parsed = PaletteQuery(query)
        switch sublist {
        case .projects:
            // The pinned rows come last, so the highlighted row's offset is the same in the list and in the footer.
            let all = projectEntries
            return numbered(filtered(all.filter { !$0.pinned }, parsed)) + all.filter(\.pinned)
        case .appearance: return filtered(appearanceEntries, parsed)
        case .theme: return filtered(themeEntries, parsed)
        case nil: break
        }
        var out: [Entry] = []
        if !parsed.actionsOnly { out += recentEntries(parsed) }
        out += filtered(sessionEntries, parsed)
        out += filtered(navigationEntries, parsed)
        out += filtered(workflowEntries, parsed)
        out += filtered(settingsEntries, parsed)
        return out
    }

    /// "Run workflow: …" for each of your workflows and the open project's nook.json ones, in the open session's folder
    /// (else your last project), with nothing for `{{input}}`; Settings › Automation › Workflows asks for input.
    private var workflowEntries: [Entry] {
        let folder = current?.folder.isEmpty == false ? current!.folder : WorkspaceSettings.shared.lastProject
        guard !folder.isEmpty else { return [] }
        let runner = AgentWorkflowRunner.shared
        let own = runner.workflows
        let project = runner.projectWorkflows(folder: folder).filter { flow in !own.contains { $0.name == flow.name } }
        return (own + project).map { workflow in
            Entry(id: "w:" + workflow.id.uuidString, group: .navigation, symbol: "list.number",
                  title: tr("palette.workflow.run", workflow.name), detail: AgentPathFormat.tilde(folder)) {
                try? AgentWorkflowLaunch.start(workflow, input: "", folder: folder)
                viewModel.show(.panel(.agents))
                return false
            }
        }
    }

    /// Keeps the entries that match every word, the best match first, in their order otherwise.
    private func filtered(_ list: [Entry], _ parsed: PaletteQuery) -> [Entry] {
        guard !parsed.isEmpty else { return list }
        return list.enumerated()
            .compactMap { offset, entry in parsed.match(title: entry.title, detail: entry.detail).map { (entry, $0, offset) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
            .map(\.0)
    }

    /// The sessions you open often and lately (from `SessionHistory`), the open one left out.
    private func recentEntries(_ parsed: PaletteQuery) -> [Entry] {
        let candidates = sessions.filter { $0.id != current?.id }.map { item in
            PaletteRanking.Candidate(id: item.id, title: item.title, detail: Self.detail(item), updated: item.started ?? .distantPast)
        }
        let ranked = PaletteRanking.sessions(candidates, query: parsed, usage: SessionHistory.shared.usage,
                                             picks: SessionHistory.shared.picks, limit: parsed.isEmpty ? 6 : 12)
        return ranked.map { candidate in
            Entry(id: candidate.id, group: .recent, symbol: "bubble.left.and.text.bubble.right", title: candidate.title,
                  detail: candidate.detail, dragSession: Self.runID(candidate.id)) {
                SessionHistory.shared.picked(candidate.id, for: parsed)
                viewModel.selectedAgentID = candidate.id
                return false
            }
        }
    }

    /// The run id of a session Nook runs ("run:<uuid>"); nil for any other row, which does not drag.
    private static func runID(_ id: String) -> String? {
        id.hasPrefix("run:") ? UUID(uuidString: String(id.dropFirst(4)))?.uuidString : nil
    }

    private static func detail(_ item: AgentListItem) -> String {
        [item.agent, item.folder, item.branch ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// What can be done with the open session.
    private var sessionEntries: [Entry] {
        guard let current else { return [] }
        let actions = OpenSessionActions(item: current, app: app)
        var out: [Entry] = [
            Entry(id: "s:pin", group: .session, symbol: actions.pinned ? "pin.slash" : "pin",
                  title: actions.pinned ? tr("inbox.unpin") : tr("inbox.pin"), command: "session.pin") { _ = actions.togglePin(); return false },
        ]
        if !(actions.settled && current.id.hasPrefix("past:")) {
            out.append(Entry(id: "s:settle", group: .session, symbol: actions.settled ? "arrow.uturn.backward" : "checkmark",
                             title: actions.settled ? tr("inbox.reopen") : tr("inbox.settle"), command: "session.settle") {
                _ = actions.toggleSettled(); return false
            })
        }
        if actions.canSnooze {
            out.append(Entry(id: "s:snooze:untilNeeded", group: .session, symbol: "clock",
                             title: tr("agents.snooze.menu") + ": " + tr("snooze.untilNeeded")) {
                actions.snoozeUntilNeeded(); return false
            })
            // The snooze options of Settings › Sessions, soonest first, without a today one whose time has passed.
            for item in SnoozeOption.menu(InboxStore.shared.snoozeOptions, now: Date()) {
                out.append(Entry(id: "s:snooze:" + item.option.id, group: .session, symbol: "clock",
                                 title: tr("agents.snooze.menu") + ": " + SnoozeText.title(item.option)) {
                    actions.snooze(until: item.option.end(from: Date()) ?? item.end); return false
                })
            }
            if let reset = actions.limitResetsAt {
                out.append(Entry(id: "s:snooze:limitReset", group: .session, symbol: "clock",
                                 title: tr("agents.snooze.menu") + ": " + SnoozeText.untilReset(reset)) {
                    actions.snooze(until: reset); return false
                })
            }
        }
        // Listed under another project (the agent keeps its folder), and a folder that moved found again.
        if current.id.hasPrefix("run:"), let id = UUID(uuidString: String(current.id.dropFirst(4))) {
            for path in app.workspace.moveTargets(for: id) {
                out.append(Entry(id: "s:move:" + path, group: .session, symbol: "folder",
                                 title: tr("session.move.to", app.workspace.settings.projectDisplayName(path)),
                                 detail: AgentPathFormat.tilde(path)) {
                    app.workspace.moveSession(id, toProject: path); return false
                })
            }
            if app.workspace.canContinueElsewhere(id) {
                for place in app.workspace.continueTargets(for: id) {
                    out.append(Entry(id: "s:continueOn:" + (place.machineID ?? "mac"), group: .session, symbol: "arrow.right.circle",
                                     title: tr("session.continueOn.to", app.workspace.placeName(place))) {
                        app.confirmContinueOn(id, place: place); return false
                    })
                }
            }
            if app.workspace.folderGone(id) {
                out.append(Entry(id: "s:locateFolder", group: .session, symbol: "folder.badge.questionmark",
                                 title: tr("session.locateFolder")) {
                    app.locateFolder(forRun: id); return false
                })
            }
        }
        if actions.canRename {
            out.append(Entry(id: "s:rename", group: .session, symbol: "pencil", title: tr("palette.rename"),
                             command: "session.rename") { _ = actions.rename(); return false })
        }
        if actions.canFork {
            out.append(Entry(id: "s:fork", group: .session, symbol: "arrow.triangle.branch", title: tr("agents.fork")) {
                if let id = actions.fork() { viewModel.selectedAgentID = id }
                return false
            })
        }
        if offers("diff.toggle") {
            out.append(Entry(id: "s:diff", group: .session, symbol: "plus.forwardslash.minus", title: tr("palette.diff"),
                             command: "diff.toggle") { run("diff.toggle") })
        }
        if actions.localFolder != nil {
            out.append(Entry(id: "s:editor", group: .session, symbol: "chevron.left.forwardslash.chevron.right",
                             title: tr("palette.openInEditor"), detail: current.folder, command: "session.openInEditor") {
                _ = actions.openInEditor(); return false
            })
        }
        if let branch = current.branch, !branch.isEmpty {
            out.append(Entry(id: "s:branch", group: .session, symbol: "arrow.triangle.branch", title: tr("inbox.copy.branch"),
                             detail: branch) { actions.copy(branch); return false })
        }
        if !current.path.isEmpty {
            out.append(Entry(id: "s:path", group: .session, symbol: "doc.on.doc", title: tr("inbox.copy.path"),
                             detail: current.path) { actions.copy(current.path); return false })
        }
        out.append(Entry(id: "s:reference", group: .session, symbol: "link", title: tr("palette.copyReference"),
                         command: "session.copyReference") { _ = actions.copyReference(); return false })
        // The open session's title, written again.
        if current.id.hasPrefix("run:"), let id = UUID(uuidString: String(current.id.dropFirst(4))), app.workspace.run(id) != nil {
            out.append(Entry(id: "s:retitle", group: .session, symbol: "wand.and.stars", title: tr("ws.title.regenerate")) {
                app.workspace.regenerateTitle(id); return false
            })
        }
        // The open session's agent starts again in the same conversation, so new skills, plugins and MCP servers count.
        if current.id.hasPrefix("run:"), let id = UUID(uuidString: String(current.id.dropFirst(4))),
           app.workspace.canRestartAgent(id) {
            out.append(Entry(id: "s:restartAgent", group: .session, symbol: "arrow.clockwise", title: tr("agents.restartAgent")) {
                app.workspace.restartAgent(id); return false
            })
        }
        if actions.canInterrupt {
            out.append(Entry(id: "s:interrupt", group: .session, symbol: "stop.circle", title: tr("palette.interrupt"),
                             command: "session.interrupt") { _ = actions.interrupt(); return false })
        }
        return out
    }

    private var navigationEntries: [Entry] {
        var out: [Entry] = [
            // As the new-session button: the project first.
            Entry(id: "n:new", group: .navigation, symbol: "square.and.pencil", title: tr("agents.newSession"),
                  command: "session.new") { open(.projects) },
        ]
        if SessionHistory.shared.trail.canGoBack {
            out.append(Entry(id: "n:back", group: .navigation, symbol: "chevron.left", title: tr("palette.back"),
                             command: "session.back") { run("session.back") })
        }
        if SessionHistory.shared.trail.canGoForward {
            out.append(Entry(id: "n:forward", group: .navigation, symbol: "chevron.right", title: tr("palette.forward"),
                             command: "session.forward") { run("session.forward") })
        }
        out += [
            Entry(id: "n:search", group: .navigation, symbol: "magnifyingglass", title: tr("keys.command.search.toggle"),
                  command: "search.toggle") { run("search.toggle") },
            Entry(id: "n:pulls", group: .navigation, symbol: PullRequestIcon.generic, title: tr("agents.footer.pullRequests")) {
                viewModel.selectedAgentID = AgentsPage.pullRequests; return false
            },
            Entry(id: "n:issues", group: .navigation, symbol: "smallcircle.filled.circle", title: tr("issues.title"), detail: tr("issues.footerHint")) {
                viewModel.selectedAgentID = AgentsPage.issues; return false
            },
            Entry(id: "n:actions", group: .navigation, symbol: "play.circle", title: tr("actions.title"), detail: tr("actions.footerHint")) {
                viewModel.selectedAgentID = AgentsPage.actions; return false
            },
            Entry(id: "n:terminals", group: .navigation, symbol: "terminal", title: tr("agents.footer.terminals")) {
                viewModel.selectedAgentID = AgentsPage.terminals; return false
            },
            Entry(id: "n:browser", group: .navigation, symbol: "globe", title: tr("agents.footer.browser")) {
                viewModel.selectedAgentID = AgentsPage.browser; return false
            },
            Entry(id: "n:simulator", group: .navigation, symbol: "iphone", title: tr("agents.footer.simulator")) {
                viewModel.selectedAgentID = AgentsPage.simulator; return false
            },
            Entry(id: "n:worktrees", group: .navigation, symbol: "arrow.triangle.branch", title: tr("agents.footer.worktrees")) {
                viewModel.selectedAgentID = AgentsPage.worktrees; return false
            },
        ]
        // The panels, where the open page has them.
        for (command, symbol) in [("sidebar.toggle", "sidebar.left"), ("terminal.toggle", "terminal"),
                                  ("sidePanel.toggle", "sidebar.right"), ("sessionPanel.toggle", "list.bullet.rectangle")] where offers(command) {
            out.append(Entry(id: "n:" + command, group: .navigation, symbol: symbol, title: tr("keys.command." + command),
                             command: command) { run(command) })
        }
        return out
    }

    private var settingsEntries: [Entry] {
        [
            Entry(id: "x:settings", group: .settings, symbol: "gearshape", title: tr("agents.footer.settings")) {
                app.openSettings(); return false
            },
            Entry(id: "x:shortcuts", group: .settings, symbol: "keyboard", title: tr("palette.shortcuts")) {
                app.openSettings(section: .shortcuts); return false
            },
            Entry(id: "x:appearance", group: .settings, symbol: "circle.lefthalf.filled", title: tr("palette.appearance"),
                  detail: SettingsView.title(for: AppSettings.shared.appearanceMode)) { open(.appearance) },
            Entry(id: "x:theme", group: .settings, symbol: "paintpalette", title: tr("palette.theme"),
                  detail: currentThemeTitle) { open(.theme) },
            Entry(id: "x:usage", group: .settings, symbol: "chart.bar", title: tr("agents.footer.usage")) {
                app.usageModalOpen = true; return false
            },
            Entry(id: "x:triage", group: .settings, symbol: "stethoscope", title: tr("palette.triage")) {
                let build = NookTriage.build(info: Bundle.main.infoDictionary ?? [:])
                PromptLinkInbox.shared.pending = PromptLink(text: NookTriage.prompt(build: build, supportFolder: NookPaths.supportDirectory.path))
                viewModel.selectedAgentID = "new"
                return false
            },
        ]
    }

    /// Steps into a list in place of the commands; the palette stays open.
    private func open(_ list: Sublist) -> Bool {
        sublist = list
        query = ""
        return true
    }

    /// Whether Nook's windows show the dark palette now.
    private var showsDark: Bool {
        AppSettings.shared.appearanceMode.isDark(systemIsDark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    /// The theme the windows show now.
    private var currentThemeTitle: String {
        let settings = AppSettings.shared
        let id = showsDark ? settings.darkThemeID : settings.lightThemeID
        return settings.themes.first { $0.id == id }.map(SettingsView.title(for:)) ?? ""
    }

    /// "Change appearance…": System, Light or Dark for Nook's windows (Settings › Appearance has the same choice).
    private var appearanceEntries: [Entry] {
        let current = AppSettings.shared.appearanceMode
        return NookAppearanceMode.allCases.map { mode in
            let symbol: String
            switch mode {
            case .system: symbol = "circle.lefthalf.filled"
            case .light: symbol = "sun.max"
            case .dark: symbol = "moon"
            }
            return Entry(id: "a:" + mode.rawValue, group: .appearance, symbol: symbol, title: SettingsView.title(for: mode),
                         detail: mode == current ? tr("palette.current") : "") {
                AppSettings.shared.appearanceMode = mode
                return false
            }
        }
    }

    /// "Change theme…": every theme; the one chosen is used for the appearance that shows now, or for the only one it has.
    private var themeEntries: [Entry] {
        let settings = AppSettings.shared
        let dark = showsDark
        let currentID = dark ? settings.darkThemeID : settings.lightThemeID
        return settings.themes.map { theme in
            Entry(id: "t:" + theme.id, group: .theme, symbol: "paintpalette", title: SettingsView.title(for: theme),
                  detail: theme.id == currentID ? tr("palette.current") : "") {
                if (dark && theme.dark != nil) || theme.light == nil {
                    settings.darkThemeID = theme.id
                } else {
                    settings.lightThemeID = theme.id
                }
                return false
            }
        }
    }

    /// "New session in…" (and the new-session button): your favorite projects, then the recent ones, then a session
    /// without a project, in a folder of its own under ~/.nook/scratch, and a new project.
    private var projectEntries: [Entry] {
        let settings = app.workspace.settings
        var seen = Set<String>()
        let paths = (settings.favoriteProjects + settings.recentProjects)
            .filter { seen.insert($0).inserted && !settings.isArchivedProject($0) && !ScratchProjects.isScratch($0) }
        var out = paths.map { path in
            Entry(id: "p:" + path, group: .projects, symbol: "folder", title: settings.projectDisplayName(path),
                  detail: AgentPathFormat.tilde(path), project: path) {
                PromptLinkInbox.shared.requestProject(path)
                viewModel.selectedAgentID = "new"
                return false
            }
        }
        out.append(Entry(id: "p:none", group: .projects, symbol: "tray", title: tr("ws.new.noProject"),
                         detail: tr("ws.new.noProjectDetail"), pinned: true) {
            // A scratch path that is not there yet: the composer makes the folder as it opens on it, and removes it
            // again when you leave it without starting anything.
            let folder = NookPaths.scratchDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).path
            PromptLinkInbox.shared.requestProject(folder)
            viewModel.selectedAgentID = "new"
            return false
        })
        // A folder already on this Mac, kept as a project (the composer's "Add existing project…"). The panel waits a
        // turn, so it opens after the palette closed.
        out.append(Entry(id: "p:existing", group: .projects, symbol: "folder.badge.plus", title: tr("ws.new.addExisting"),
                         detail: tr("ws.new.addExistingDetail"), pinned: true) {
            DispatchQueue.main.async {
                guard let path = ProjectFolderPanel.choose() else { return }
                settings.addProject(path)
                settings.rememberProject(path)
                PromptLinkInbox.shared.requestProject(path)
                viewModel.selectedAgentID = "new"
            }
            return false
        })
        // A repository cloned in the background; once it is done it becomes a project and the composer opens on it
        // (the composer's "Clone a repository…"). It takes a Git URL, a GitHub page or "owner/repo".
        out.append(Entry(id: "p:clone", group: .projects, symbol: "arrow.down.circle", title: tr("ws.new.clone"),
                         detail: tr("inbox.project.source.urlDetail"), pinned: true) {
            viewModel.requestAddProject(clone: true)
            return false
        })
        // A new folder with a repository in it, offered to publish on GitHub at once (the composer's "New project…").
        out.append(Entry(id: "p:new", group: .projects, symbol: "plus.rectangle.on.folder", title: tr("sc.newProject"),
                         detail: tr("sc.newProject.detail"), pinned: true) {
            viewModel.selectedAgentID = "new"
            PromptLinkInbox.shared.requestNewProject()
            return false
        })
        return out
    }

    /// The first nine rows of a list get ⌘1…⌘9.
    private func numbered(_ list: [Entry]) -> [Entry] {
        list.enumerated().map { offset, entry in
            var entry = entry
            if offset < 9 { entry.keyHint = "⌘\(offset + 1)" }
            return entry
        }
    }

    // MARK: Commands

    private func offers(_ command: String) -> Bool {
        KeyCommandCenter.shared.offers(command, in: NSApp.keyWindow)
    }

    /// Runs a keybinding command as its key would; the palette closes first, so the command acts on the page under it.
    private func run(_ command: String) -> Bool {
        let window = NSApp.keyWindow
        DispatchQueue.main.async { KeyCommandCenter.shared.run(command, in: window) }
        return false
    }

    private func shortcut(_ command: String?) -> String? {
        guard let command else { return nil }
        return Keybindings.chords(for: command, rules: KeyCommandCenter.shared.rules).first?.symbols
    }

    // MARK: View

    var body: some View {
        let list = entries
        VStack(spacing: 0) {
            NookSearchField(prompt: sublist?.placeholder ?? tr("palette.placeholder"),
                            text: $query, style: .large, focus: $focused,
                            onSubmit: { perform(list) }, onEscape: escape, onClose: close)
                .padding(.horizontal, NookTheme.Spacing.xs)
            NookDivider()
            if list.isEmpty {
                ListEmptyNote(sublist?.emptyNote ?? tr("palette.none"), padding: NookTheme.Spacing.xl)
            } else {
                let scrolled = list.filter { !$0.pinned }
                if !scrolled.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                                ForEach(Array(scrolled.enumerated()), id: \.element.id) { offset, entry in
                                    if offset == 0 || scrolled[offset - 1].group != entry.group {
                                        NookSectionLabel(entry.group.title, inset: NookTheme.Spacing.md)
                                            .padding(.top, offset == 0 ? NookTheme.Spacing.xxs : NookTheme.Spacing.sm)
                                            .padding(.bottom, NookTheme.Spacing.xxs)
                                    }
                                    listRow(entry, offset: offset, in: list)
                                        .id(entry.id)
                                }
                            }
                            .padding(NookTheme.Spacing.sm)
                        }
                        .frame(maxHeight: 360)
                        // The arrow keys keep the highlighted row in view; a row the pointer moved to is already in view.
                        .onChange(of: index) { _, value in
                            guard scrolled.indices.contains(value) else { return }
                            withAnimation(NookTheme.scroll) { proxy.scrollTo(scrolled[value].id) }
                        }
                    }
                }
                // The pinned rows stay in view under the list, however long it is or whatever you typed.
                if scrolled.count < list.count {
                    if !scrolled.isEmpty { NookDivider() }
                    VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                        ForEach(Array(list.enumerated()).filter { $0.element.pinned }, id: \.element.id) { offset, entry in
                            listRow(entry, offset: offset, in: list)
                        }
                    }
                    .padding(NookTheme.Spacing.sm)
                }
            }
        }
        .paletteCard()
        .focusOnAppear($focused)
        .onChange(of: query) { _, _ in index = 0 }
        .onChange(of: sublist) { _, _ in index = 0 }
        .onWindowKeyDown { event in
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // ⌘1…⌘9 pick the row with that number.
            if modifiers == .command, let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit),
               list.indices.contains(digit - 1), list[digit - 1].keyHint != nil {
                index = digit - 1
                perform(list)
                return true
            }
            guard modifiers.isEmpty else { return false }
            switch Int(event.keyCode) {
            case kVK_DownArrow: index = min(index + 1, max(0, list.count - 1))
            case kVK_UpArrow: index = max(index - 1, 0)
            case kVK_Escape: escape()
            default: return false
            }
            return true
        }
    }

    /// A row at `offset` in `list`: the pointer and the arrow keys share one highlighted row.
    private func listRow(_ entry: Entry, offset: Int, in list: [Entry]) -> some View {
        row(entry, selected: offset == index)
            .onHover { if $0 { index = offset } }
            .nookClickable()
            .onTapGesture { index = offset; perform(list) }
            // Dragged onto the composer under the palette, a session becomes its chip, as a row of the Agents list
            // does; the palette closes as the drag starts so the composer can take the drop.
            .sessionLinkDrag(id: entry.dragSession, title: entry.title, onStart: close)
    }

    private func row(_ entry: Entry, selected: Bool) -> some View {
        PaletteRow(symbol: entry.symbol, project: entry.project, projectIcon: entry.project.flatMap(app.workspace.settings.projectIcon),
                   title: entry.title, detail: entry.detail, selected: selected,
                   keyHint: entry.keyHint ?? shortcut(entry.command),
                   steps: ["n:new", "x:appearance", "x:theme"].contains(entry.id))
    }

    /// Escape: back from a list it stepped into, else closes (also from the projects the new-session button opened on).
    private func escape() {
        if sublist != nil, !(startsInProjects && sublist == .projects) {
            sublist = nil
            query = ""
        } else {
            close()
        }
    }

    private func perform(_ list: [Entry]) {
        guard list.indices.contains(index) else { return }
        if !list[index].run() { close() }
    }
}

/// A row of a palette (⇧⌘K, the new-session projects, "Add project"): a symbol (or a site's logo, or a project's icon), the title, a detail,
/// the key that runs it and a chevron when it steps into a list. Lit while the pointer or the arrow keys are on it.
struct PaletteRow: View {
    let symbol: String
    var site: String? = nil
    /// A project's folder: its icon (`projectIcon`, else the project's favicon or app icon) stands in for the symbol.
    var project: String? = nil
    var projectIcon: ProjectIcon? = nil
    let title: String
    var detail = ""
    let selected: Bool
    var keyHint: String? = nil
    var steps = false

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let project {
                    ProjectIconView(icon: projectIcon, size: 16, folder: project, symbol: symbol)
                        .foregroundStyle(selected ? NookTheme.iris : NookTheme.textTertiary)
                } else if let site {
                    SiteIcon(domain: site, fallback: symbol, tint: selected ? NookTheme.iris : NookTheme.textTertiary, size: 14)
                } else {
                    NookSymbol(symbol, size: 13).font(NookTheme.font(12, .medium))
                        .foregroundStyle(selected ? NookTheme.iris : NookTheme.textTertiary)
                }
            }
            .frame(width: 18)
            Text(title).font(NookTheme.TextStyle.body).foregroundStyle(NookTheme.paper).lineLimit(1)
            if !detail.isEmpty {
                Text(detail).font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let keyHint { NookKeyHint(text: keyHint) }
            if steps {
                Image(icon: "chevron.right").font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .roundedBackground(selected ? NookTheme.smoke : .clear, radius: NookTheme.Radius.control)
        .contentShape(Rectangle())
    }
}

extension View {
    /// The card a palette floats in over the tab: as wide as a narrow tab allows, never wider than the usual 480.
    func paletteCard() -> some View {
        frame(maxWidth: .infinity)
            .frame(maxWidth: 480)
            .cardBackground(NookTheme.graphite, stroke: NookTheme.line2, radius: NookTheme.Radius.sheet)
            .shadow(color: .black.opacity(0.5), radius: 24, y: 8)
            .padding(.horizontal, NookTheme.Spacing.lg)
    }
}
