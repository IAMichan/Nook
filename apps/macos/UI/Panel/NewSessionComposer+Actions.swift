import SwiftUI
import AppKit

/// What the composer does: drafts, the project and machine it starts in, the agent it starts, and starting it.
extension NewSessionComposer {
    // MARK: Actions

    /// A link only fills the draft (and picks a project, agent or model when they exist here); you read it and press send.
    func applyPromptLink() {
        guard let link = promptLinks.pending else { return }
        promptLinks.pending = nil
        // What you were writing stays, under the link's text.
        // A link for a project fills that project's draft.
        if let path = link.project, FileManager.default.fileExists(atPath: path) { open(path) }
        let draft = task.text.trimmingCharacters(in: .whitespacesAndNewlines)
        setTask(draft.isEmpty || draft == link.text ? link.text : link.text + "\n\n" + draft)
        if let name = link.agent?.lowercased(),
           let provider = RunProvider.allCases.first(where: { $0.rawValue == name || $0.displayName.lowercased() == name }) {
            choose(provider, account: rememberedProfile(for: provider) ?? app.profiles.preferredProfile(provider.kind).id)
            if let model = link.model { config.model = model }
        }
        linkNotice = link.warnings.contains(.strippedHiddenCharacters) ? tr("promptLink.stripped") : tr("promptLink.filled")
    }

    /// "Check out" on a pull request link: the branch in a worktree of its own, the composer on it with the link's words
    /// as the draft (nothing is sent), and the checkout in the action log.
    func checkOutLinkedPullRequest(_ link: PromptLink, _ pull: PromptLink.PullRequest) {
        checkingOut = true
        Task {
            let label = "\(pull.repository)#\(pull.number)"
            do {
                let path = try await app.pullRequestLinkWorktree(pull)
                app.store.audit(tool: "prompt_link_pr_checkout", args: label, result: path)
                promptLinks.pendingCheckout = nil
                var draft = link
                draft.pullRequest = nil
                if !draft.text.isEmpty { promptLinks.pending = draft }
                promptLinks.requestProject(path)
            } catch {
                app.store.audit(tool: "prompt_link_pr_checkout", args: label, result: "error: " + error.localizedDescription)
                ToastCenter.shared.error(error, title: tr("agents.pr.checkout.failed"))
            }
            checkingOut = false
        }
    }

    /// "@agent …" in a chat: its task and the chat (as a reference with its messages) fill the box, for you to choose the
    /// project, the agent and the rest before you start it. Words you had typed here go to the stash first, so nothing is lost.
    func applyChatRequest() {
        guard let request = promptLinks.pendingChat else { return }
        promptLinks.pendingChat = nil
        for (id, text) in request.excerpts { composerModel.keep(id, text: text) }
        if hasTask, task.text != request.text {
            ComposerDraftStore.shared.pushToStash(task.text)
            ToastCenter.shared.success(tr("ws.new.draftStashed"))
        }
        setTask(request.text)
        linkNotice = tr("chats.agent.attached")
        DispatchQueue.main.async { focused = true }
    }

    /// A project's "+" in the Agents list (or an unsent draft's row) opens the composer on that folder's own draft.
    func applyRequestedProject() {
        guard let request = promptLinks.pendingProject, request.id != appliedProjectRequest else { return }
        appliedProjectRequest = request.id
        showClone = false
        if let id = NewSessionDraftKey.machineID(request.path) {
            if let machine = RemoteMachines.load().first(where: { $0.id == id }) { openMachine(machine) }
        } else if FileManager.default.fileExists(atPath: request.path) {
            open(request.path, isolation: request.isolation)
            if let text = request.text, text != task.text {
                if hasTask { ComposerDraftStore.shared.pushToStash(task.text); ToastCenter.shared.success(tr("ws.new.draftStashed")) }
                setTask(text)
            }
        } else if ScratchProjects.isScratch(request.path) {
            // A draft without a project whose empty folder went: a new one, with the words.
            openNoProject(draft: NewSessionDraftKey.folder(request.path))
        }
        DispatchQueue.main.async { focused = true }
    }

    /// "New project…" from the command palette: the save panel waits a turn, so it opens after the palette closed.
    func applyNewProjectRequest() {
        guard promptLinks.claimNewProject() else { return }
        DispatchQueue.main.async { chooseNewProject() }
    }

    /// Back where you left it when the notch closed, else a fresh box with your last choices (and the task you were
    /// typing before Nook quit). Opened from a session, the box shows that session's project.
    func restoreOrPrepare() {
        if let key = NewSessionDraft.lastKey, let draft = NewSessionDraft.saved[key] {
            load(draft)
        } else {
            prepare()
        }
        // The one shared draft of an earlier Nook goes to the folder it opens on, or to the stash when that has its own.
        let store = ComposerDraftStore.shared
        if let legacy = store.draft(for: NewSessionDraftKey.legacy) {
            store.save(sessionID: NewSessionDraftKey.legacy, text: "")
            if !hasTask { setTask(legacy) } else if legacy != task.text { store.pushToStash(legacy) }
        }
        openOriginProject()
        store.openNewSession = draftKey
    }

    /// ⌘N or New session while a session was open: that session's project (its main checkout, not the agent's worktree).
    /// A project request (a folder's pencil, a link) comes after
    /// and wins.
    private func openOriginProject() {
        guard let origin = app.viewModel.newSessionOrigin else { return }
        app.viewModel.newSessionOrigin = nil
        guard let folder = originFolder(origin) else { return }
        open(folder)
    }

    /// The folder a session at `id` works in on this Mac; nil for a page, a session elsewhere, or one without a project.
    private func originFolder(_ id: String) -> String? {
        let path: String?
        if id.hasPrefix("run:"), let uuid = UUID(uuidString: String(id.dropFirst(4))) {
            guard let run = workspace.run(uuid), run.remote == nil else { return nil }
            path = run.projectPath
        } else if id.hasPrefix("past:") {
            let key = String(id.dropFirst(5))
            path = app.history.sessions.first { $0.id == key }?.cwd
        } else {
            path = app.agentSessions.first { $0.id == id }?.cwd
        }
        guard let path, !path.isEmpty, !ScratchProjects.isScratch(path) else { return nil }
        let folder = WorktreeOrigin.checkoutPath(of: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue,
              !ScratchProjects.isScratch(folder) else { return nil }
        return folder
    }

    /// Shows a parked draft: its words, pictures and every choice around them.
    private func load(_ draft: NewSessionDraft) {
        started = false
        error = nil
        linkNotice = nil
        config = draft.config
        config.task = ""
        setTask(draft.config.task)
        images = draft.images
        project = draft.project
        allowShared = draft.allowShared
        showClone = draft.showClone
        cloneURL = draft.cloneURL
        pendingID = draft.pendingID
        remoteMachine = draft.remoteMachine
        remoteFolder = draft.remoteFolder
        remoteFolderNeedsTyping = draft.remoteFolderNeedsTyping
        keepCheckout = draft.keepCheckout
        for (id, text) in draft.excerpts { composerModel.keep(id, text: text) }
        // A project still being inspected when the notch closed is looked at again, and so is one that was no
        // repository then: it may have become one (git init), or was inspected before git was found at launch.
        if project?.repoRoot == nil, !config.projectPath.isEmpty, remoteMachine == nil,
           FileManager.default.fileExists(atPath: config.projectPath) {
            select(config.projectPath)
        }
    }

    /// Closing the notch (or switching tabs) parks the box; it comes back on the same draft.
    func keepDraft() {
        park()
        NewSessionDraft.lastKey = draftKey
        if ComposerDraftStore.shared.openNewSession == draftKey { ComposerDraftStore.shared.openNewSession = nil }
    }

    /// Keeps this draft as it is for when its folder opens again. A folder made for "No project" with nothing typed goes.
    private func park() {
        let key = draftKey
        guard !started else { NewSessionDraft.saved[key] = nil; return }
        if remoteMachine == nil, ScratchProjects.isScratch(config.projectPath), !hasTask, images.isEmpty {
            discardScratchIfUnused(config.projectPath)
            NewSessionDraft.saved[key] = nil
            return
        }
        NewSessionDraft.saved[key] = NewSessionDraft(
            config: configured(task: task.text), images: images, project: project, allowShared: allowShared, showClone: showClone,
            cloneURL: cloneURL, pendingID: pendingID, remoteMachine: remoteMachine, remoteFolder: remoteFolder,
            remoteFolderNeedsTyping: remoteFolderNeedsTyping, excerpts: composerModel.excerpts, comparing: comparing, keepCheckout: keepCheckout)
    }

    /// Opens `folder`'s own draft: parked as you left it, else its words from `ComposerDraftStore` with the folder's
    /// choices, else an empty box with them. The draft shown before waits under its own folder.
    private func open(_ folder: String, isolation: IsolationMode? = nil) {
        let key = NewSessionDraftKey.folder(folder)
        if key != draftKey {
            park()
            if let draft = NewSessionDraft.saved[key] {
                load(draft)
            } else {
                clearBox()
                select(folder)
                if let words = ComposerDraftStore.shared.draft(for: key) { setTask(words) }
            }
        }
        if let isolation {
            config.isolation = isolation
            keepCheckout = isolation == .folder
        }
    }

    /// A "No project" draft whose empty folder went (Nook removes those): a new folder for it, with its words.
    private func openNoProject(draft key: String) {
        park()
        clearBox()
        let store = ComposerDraftStore.shared
        let words = store.draft(for: key) ?? ""
        do {
            select(try ScratchProjects.create(prompt: words))
            if !words.isEmpty { setTask(words) }
            store.save(sessionID: key, text: "")
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    /// Drops an unsent draft from the list: its words and, when it was parked, everything around them.
    static func discardDraft(_ key: String, workspace: WorkspaceManager? = nil) {
        NewSessionDraft.discard(key)
        ComposerDraftStore.shared.save(sessionID: key, text: "")
        if case .folder(let path) = NewSessionDraftKey.place(of: key), workspace?.usesFolder(path) != true {
            ScratchProjects.discardIfEmpty(path)
        }
    }

    /// The same for a machine over SSH.
    private func openMachine(_ machine: RemoteMachine) {
        let key = NewSessionDraftKey.machine(machine.id)
        guard key != draftKey else { return }
        park()
        if let draft = NewSessionDraft.saved[key] {
            load(draft)
        } else {
            clearBox()
            applyFolderDefaults(nil)
            chooseMachine(machine)
            if let words = ComposerDraftStore.shared.draft(for: key) { setTask(words) }
        }
    }

    /// An empty box with nothing chosen yet, without touching the stored words of the draft shown before.
    private func clearBox() {
        task.text = ""
        hasTask = false
        started = false
        images = []
        comparing = []
        project = nil
        showClone = false
        cloneURL = ""
        remoteMachine = nil
        remoteFolder = ""
        remoteFolderNeedsTyping = false
        allowShared = false
        keepCheckout = false
        error = nil
        linkNotice = nil
        pendingID = UUID()
        config = NewRunConfig()
        config.worktreeRoot = settings.worktreeRoot
    }

    /// A folder picked in the heading. What you typed goes along to it;
    /// with nothing typed, that folder's own draft opens.
    func pick(_ path: String) {
        guard hasTask || !images.isEmpty else { return open(path) }
        moveDraft { select(path) }
    }

    func pickMachine(_ machine: RemoteMachine) {
        let project = config.projectPath
        if hasTask || !images.isEmpty {
            moveDraft { chooseMachine(machine) }
        } else {
            openMachine(machine)
        }
        // The project open here goes along: its folder there, found or cloned.
        guard remoteMachine?.id == machine.id else { return }
        followProject(project, on: machine)
    }

    /// A project chosen in the heading's menu (picked, a folder chosen, added, made or cloned): on this Mac it opens there;
    /// with a machine chosen it stays on that machine, in the project's folder there.
    func pickProject(_ path: String) {
        if let remoteMachine, !ScratchProjects.isScratch(path) {
            pickOnMachine(path, machine: remoteMachine)
        } else {
            pick(path)
        }
    }

    /// A project picked in the heading while the session runs on a machine: it stays on that machine and works in the
    /// project's folder there, so a project is picked once, not again as a folder on the machine.
    func pickOnMachine(_ path: String, machine: RemoteMachine) {
        guard path != config.projectPath || remoteFolder.isEmpty else { return }
        config.projectPath = path
        if !ScratchProjects.isScratch(path), WorktreeOrigin.checkoutPath(of: path) == path { settings.lastProject = path }
        error = nil
        followProject(path, on: machine)
    }

    /// Points the folder on `machine` at this Mac's `project`: the folder it used there before, else the one the machine
    /// has (`RemoteFolderFinder`), else a clone made there now. A folder you type meanwhile is kept.
    func followProject(_ project: String, on machine: RemoteMachine) {
        // A computer with Nook says which folders it works in itself.
        if let pairing = machine.nookMachine, !ScratchProjects.isScratch(project) {
            return followOnNookComputer(project, pairing: pairing)
        }
        guard !project.isEmpty, !ScratchProjects.isScratch(project) else {
            remoteFolderNeedsTyping = true
            return
        }
        remoteFolderNeedsTyping = false
        if let known = machine.folder(for: project) {
            remoteFolder = known
            return
        }
        findRemoteFolder(on: machine, project: project)
    }

    /// Asks `machine` where this Mac's `project` is and fills the folder in; when the machine does not have it, clones
    /// the project's repository there first. Left alone when you type a folder meanwhile, pick another project or place.
    /// Nothing found and nothing to clone: the folder used there last, to type over.
    func findRemoteFolder(on machine: RemoteMachine, project: String? = nil) {
        let project = project ?? config.projectPath
        guard machine.nookMachine == nil, !project.isEmpty, !ScratchProjects.isScratch(project), machine.folder(for: project) == nil,
              RemotePasswords.shared.isUnlocked(machine) else { return }
        let fallback = remoteFolder.isEmpty ? (UserDefaults.standard.string(forKey: "agents.remoteFolder." + machine.id) ?? "~") : remoteFolder
        // Empty while it looks, so a session can not start in the folder of another project.
        remoteFolder = ""
        let password = RemotePasswords.shared.password(for: machine.id)
        let work = RemoteFolderWork(machineID: machine.id, project: project)
        remoteFolderWork = work
        // Still this project on this machine, and nothing typed meanwhile.
        let stillWanted = { remoteMachine?.id == machine.id && config.projectPath == project && remoteFolder.isEmpty }
        Task {
            let checkout = WorktreeOrigin.checkoutPath(of: project)
            let (local, outcome) = await Task.detached(priority: .userInitiated) { () -> (RemoteFolderFinder.Project?, RemoteFolderFinder.Outcome) in
                guard let local = RemoteFolderFinder.project(at: checkout, remoteURL: GitService.shared?.remoteURL(checkout)) else { return (nil, .unreachable) }
                return (local, RemoteFolderFinder.find(local, on: machine, password: password))
            }.value
            var result: String?
            if case .found(let folder) = outcome {
                result = folder
            } else if case .missing(let home?) = outcome, let local, local.remoteURL != nil, stillWanted() {
                var cloning = work
                cloning.cloning = true
                if remoteFolderWork == work { remoteFolderWork = cloning }
                let cloned = await Task.detached(priority: .userInitiated) {
                    RemoteFolderFinder.clone(local, on: machine, home: home, password: password)
                }.value
                switch cloned {
                case .success(let folder):
                    result = folder
                    ToastCenter.shared.success(tr("ws.remote.cloned", local.name, machine.name), detail: folder)
                case .failure(let failure):
                    ToastCenter.shared.error(tr("ws.remote.cloneFailed", local.name, machine.name),
                                             detail: failure.message.isEmpty ? nil : failure.message)
                }
                if remoteFolderWork == cloning { remoteFolderWork = nil }
            }
            if remoteFolderWork == work { remoteFolderWork = nil }
            guard stillWanted() else { return }
            remoteFolder = result ?? fallback
            remoteFolderNeedsTyping = result == nil
        }
    }

    /// Moves the words of this draft to wherever `change` points the box. A draft the new place already had goes to the
    /// stash (⌘S brings it back), so no words are lost.
    private func moveDraft(_ change: () -> Void) {
        let old = draftKey
        change()
        let new = draftKey
        guard new != old else { return }
        let store = ComposerDraftStore.shared
        if let earlier = store.draft(for: new), earlier != task.text {
            store.pushToStash(earlier)
            ToastCenter.shared.success(tr("ws.new.draftStashed"))
        }
        // The new place first: the box clears itself when its own draft disappears from the store (`dropIfDiscarded`).
        if !started { store.save(sessionID: new, text: task.text) }
        store.save(sessionID: old, text: "")
        NewSessionDraft.saved[old] = nil
        NewSessionDraft.saved[new] = nil
    }

    private func prepare() {
        config.worktreeRoot = settings.worktreeRoot
        let menu = projectMenu
        let last = settings.lastProject.isEmpty ? (menu.favorites.first ?? menu.recent.first) : settings.lastProject
        let initial = last.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        applyFolderDefaults(initial)
        if let initial { select(initial) }
        if !hasTask, let words = ComposerDraftStore.shared.draft(for: draftKey) { setTask(words) }
    }

    func choose(_ provider: RunProvider, account: String) {
        if config.provider != provider {
            config.provider = provider
            let defaults = settings.composerDefaults(for: config.projectPath)
            config.model = defaults.model(for: provider)
            config.effort = defaults.effort(for: provider)
            config.speedTier = nil
            config.permission = config.permission.steppedDown(within: provider.capabilities.policies)
        }
        config.profileID = account
    }

    /// The account you last chose for this agent in this folder or else anywhere, while it is still connected, else its
    /// first connected one.
    func rememberedProfile(for provider: RunProvider) -> String? {
        settings.composerDefaults(for: config.projectPath)
            .profile(for: provider, connected: app.connectedProfiles(for: provider).map(\.id))
    }

    /// Keeps what you just chose for the next new session in this folder, and as the start for folders without choices
    /// of their own. What the project sets for itself (Settings › Workspace, per project) stays out of the global defaults.
    func remember() {
        let path = config.projectPath
        if !settings.isOverridden(.provider, for: path) { settings.defaultProvider = config.provider }
        settings.setProfile(config.profileID, for: config.provider)
        if !settings.isOverridden(.model(config.provider), for: path) { settings.setModel(config.model, for: config.provider) }
        settings.defaultMode = config.mode
        if !settings.isOverridden(.permission, for: path) { settings.defaultPermission = config.permission }
        settings.setEffort(config.effort, for: config.provider)
        if !settings.isOverridden(.isolation, for: path) { settings.defaultIsolation = config.isolation }
        // What runs on another machine says nothing about this folder.
        if remoteMachine == nil { settings.rememberFolderChoices(config) }
    }

    /// Sets the choices to what a new session in `folder` starts with. Your agent for it, unless that is not connected:
    /// then your default one, or else the first that is.
    private func applyFolderDefaults(_ folder: String?) {
        let defaults = settings.composerDefaults(for: folder)
        // An agent the project switched off is never the one it starts with.
        let connected = app.connectedProviders(in: folder)
        let provider = [defaults.provider, settings.defaultProvider].first(where: connected.contains)
            ?? connected.first ?? defaults.provider
        config.provider = provider
        config.profileID = defaults.profile(for: provider, connected: app.connectedProfiles(for: provider).map(\.id))
            ?? app.profiles.preferredProfile(provider.kind).id
        config.model = defaults.model(for: provider)
        config.mode = defaults.mode
        config.permission = defaults.permission(for: provider)
        config.effort = defaults.effort(for: provider)
        config.isolation = defaults.isolation
    }

    private func chooseMachine(_ machine: RemoteMachine) {
        // The project's folder there when it is shared with this machine, else the folder used there last (and
        // `pickMachine` asks the machine for the project's folder).
        let shared = machine.folder(for: config.projectPath)
        remoteMachine = machine
        remoteFolder = shared ?? UserDefaults.standard.string(forKey: "agents.remoteFolder." + machine.id) ?? "~"
        remoteFolderNeedsTyping = shared == nil
        config.isolation = .folder
        config.extraProjects = []
        // The branches here mean nothing there: a worktree starts from the branch that folder is on, unless you type one.
        config.baseBranch = ""
        error = nil
    }

    private func discardScratchIfUnused(_ path: String) {
        guard !workspace.usesFolder(path) else { return }
        ScratchProjects.discardIfEmpty(path)
    }

    private func select(_ path: String) {
        remoteMachine = nil
        // A folder made for "No project" that nothing started in goes again when you pick another.
        if config.projectPath != path {
            discardScratchIfUnused(config.projectPath)
            applyFolderDefaults(path)
            // The MCP servers and skills follow the new project's defaults until you choose here again.
            config.sessionMCP = nil
        }
        config.projectPath = path
        config.extraProjects = ScratchProjects.isScratch(path) ? [] : SessionProjects.sanitized(config.extraProjects, own: path)
        // The next new session opens on the project you chose last, also when this one never started; a session
        // without a project leaves that alone.
        // Nor does a session in an agent's worktree: the next one opens on the repository.
        if !ScratchProjects.isScratch(path), WorktreeOrigin.checkoutPath(of: path) == path { settings.lastProject = path }
        error = nil
        if let cached = workspace.cachedProject(path) {
            applyInspectedProject(cached, for: path)
            inspectingPath = nil
        } else if let project, WorkspacePathPolicy.normalize(project.path) == WorkspacePathPolicy.normalize(path) {
            // Already shown (a parked draft): looked at again quietly, without a spinner beside a loaded folder.
            inspectingPath = nil
        } else {
            inspectingPath = path
        }
        Task {
            let info = await workspace.inspectProject(path)
            if inspectingPath == path { inspectingPath = nil }
            guard config.projectPath == path, remoteMachine == nil else { return }
            applyInspectedProject(info, for: path)
        }
    }

    private func applyInspectedProject(_ info: ProjectInfo, for path: String) {
        project = info
        // A repository root means git ran, also while `gitAvailable` is still unknown right after launch.
        let canWorktree = info.repoRoot != nil && info.hasCommits && workspace.gitAvailable != false
        if !canWorktree {
            config.isolation = .folder
        } else if !keepCheckout, config.isolation == .folder && settings.composerDefaults(for: path).isolation == .worktree {
            config.isolation = .worktree
        }
        if !config.baseBranch.isEmpty, info.branches.contains(config.baseBranch) {
            return
        }
        if let base = info.defaultBase, info.branches.contains(base) {
            config.baseBranch = base
        } else {
            config.baseBranch = info.currentBranch ?? info.branches.first ?? ""
        }
    }

    /// "No project": a new empty folder under ~/.nook/scratch, named after today and what you typed so far; it takes
    /// the prompt's name when the session starts.
    func chooseNoProject() {
        do {
            pick(try ScratchProjects.create(prompt: task.text))
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = tr("ws.new.choosePrompt")
        panel.message = tr("ws.new.chooseMessage")
        if let current = project?.path { panel.directoryURL = URL(fileURLWithPath: current) }
        guard panel.runAboveNotch() == .OK, let url = panel.url else { return }
        settings.rememberProject(url.path)
        pickProject(url.path)
    }

    /// "Add existing project…": a folder already on this Mac becomes a project, kept in the Agents list and the pickers
    /// like one added there, and the box opens on it.
    func addExistingProject() {
        guard let path = ProjectFolderPanel.choose(near: project.map { $0.repoRoot ?? $0.path }) else { return }
        settings.addProject(path)
        settings.rememberProject(path)
        pickProject(path)
    }

    /// "New project…": a new folder where you choose, with an empty repository, then the offer to publish it on GitHub
    /// (Cancel keeps it on this Mac only).
    func chooseNewProject() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = tr("sc.newProject.defaultName")
        panel.prompt = tr("sc.newProject.create")
        panel.message = tr("sc.newProject.message")
        panel.directoryURL = URL(fileURLWithPath: WorkspaceManager.cloneParent(project: project.map { $0.repoRoot ?? $0.path },
                                                                               hostLayout: false))
        guard panel.runAboveNotch() == .OK, let url = panel.url else { return }
        error = nil
        Task {
            do {
                let plan = try await workspace.createProject(at: url.path)
                // Kept as a project at once, as "Add project" in the Agents list does, not only as a recent folder.
                settings.addProject(plan.folder)
                settings.rememberProject(plan.folder)
                pickProject(plan.folder)
                newProjectPlan = plan
            } catch let failure {
                error = failure.localizedDescription
            }
        }
    }

    /// Hands the address to `CloneCenter`, which clones in the background with a notice of its own: the box is free again
    /// at once. Once the clone is done this box opens on it (`adoptClone`).
    func clone() {
        cloneURL = CloneLayout.repositoryURL(fromPage: cloneURL)
        guard GitService.isCloneURL(cloneURL) else { return }
        error = nil
        let parent = WorkspaceManager.cloneParent(project: project.map { $0.repoRoot ?? $0.path },
                                                  hostLayout: settings.cloneHostLayout)
        if let id = CloneCenter.shared.start(url: cloneURL, parent: parent, workspace: workspace) {
            pendingClone = id
            pendingCloneFrom = config.projectPath
        }
        showClone = false
        cloneURL = ""
    }

    /// The clone this box started is done: it opens on the new project, unless you picked another one meanwhile (the
    /// toast's Open is still there for it).
    func adoptClone(_ finished: CloneCenter.Finished?) {
        guard let finished, finished.id == pendingClone else { return }
        pendingClone = nil
        guard config.projectPath == pendingCloneFrom, remoteMachine == nil else { return }
        pickProject(finished.path)
    }

    /// `background` (⌥⌘↩): the session starts without opening, and the box stays for the next one with the same folder,
    /// agent and worktree choices.
    func start(background: Bool = false) {
        guard canStart else { return }
        // On a computer with Nook the session starts in Nook there, over its live connection.
        if let machine = remoteMachine, let pairing = machine.nookMachine {
            return startOnNookComputer(pairing, machineName: machine.name, background: background)
        }
        if !comparing.isEmpty, remoteMachine == nil { return startComparison(background: background) }
        starting = true
        error = nil
        var request = checkedConfig
        // A folder made for "No project" before the prompt was typed gets the prompt's name now.
        if request.remote == nil, ScratchProjects.isScratch(request.projectPath) {
            let renamed = ScratchProjects.rename(request.projectPath, prompt: request.task)
            if renamed != request.projectPath {
                moveDraft {
                    config.projectPath = renamed
                    if var info = project {
                        info.path = renamed
                        info.name = (renamed as NSString).lastPathComponent
                        info.verdict = .ok
                        project = info
                    }
                }
                request.projectPath = renamed
            }
        }
        // References in the text reach the agent as markers plus the context envelope.
        request.task = composerModel.outgoing(request.task).send
        // In Plan mode the agent is read-only; the safest permissions go along for when you continue later.
        if request.mode == .plan { request.permission = request.provider.capabilities.policies.first ?? .acceptEdits }
        let automatic = startsAutomatically
        let localProject = config.projectPath
        let shared = allowShared
        let key = draftKey
        Task {
            do {
                var finalConfig = request
                // "Automatic": this Mac, or the shared machine with the most room for its level (`MachineBalance`).
                if automatic, let place = await automaticPlace(for: request) {
                    finalConfig.remote = place
                    // The branches here mean nothing there: it starts from the branch that folder is on.
                    finalConfig.baseBranch = ""
                    ToastCenter.shared.success(tr("ws.remote.autoPicked", place.name))
                }
                let id = try await workspace.start(finalConfig, allowSharedFolder: shared)
                // Started from an issue: the session shows it, and its pull request names it.
                IssueSessionLinks.shared.claim(project: localProject, task: finalConfig.task, run: id, branch: finalConfig.branchName)
                if let remote = finalConfig.remote {
                    UserDefaults.standard.set(remote.directory, forKey: "agents.remoteFolder." + remote.machineID)
                    rememberSharedFolder(remote, project: localProject)
                }
                remember()
                ComposerDraftStore.shared.save(sessionID: key, text: "")
                started = true
                NewSessionDraft.saved[key] = nil
                setTask("")
                images = []
                pendingID = UUID()
                starting = false
                if background {
                    startedInBackground()
                } else {
                    onStarted(id)
                }
            } catch let failure {
                error = failure.localizedDescription
                starting = false
            }
        }
    }

    /// One prompt to several models: a session per model, each in its own worktree, grouped under the first. When a model
    /// fails, the prompt stays in the box (and in `ComposerDraftStore`) with only the failed models still chosen, and the
    /// box says which ones failed and why.
    private func startComparison(background: Bool = false) {
        starting = true
        error = nil
        var base = checkedConfig
        base.task = composerModel.outgoing(base.task).send
        if base.mode == .plan { base.permission = base.provider.capabilities.policies.first ?? .acceptEdits }
        let targets = comparisonTargets
        let key = draftKey
        let configs = ModelComparison.configs(base: base, targets: targets, ids: targets.map { _ in UUID() },
                                              modelName: comparisonName)
        Task {
            let outcome = await workspace.startComparison(configs, targets: targets)
            starting = false
            if !outcome.started.isEmpty { remember() }
            guard let retry = ModelComparison.retrySelection(after: outcome) else {
                ComposerDraftStore.shared.save(sessionID: key, text: "")
                started = true
                NewSessionDraft.saved[key] = nil
                setTask("")
                images = []
                comparing = []
                pendingID = UUID()
                if background {
                    startedInBackground()
                } else if let leader = outcome.leader {
                    onStarted(leader)
                }
                return
            }
            ComposerDraftStore.shared.save(sessionID: key, text: task.text)
            if retry.primary.provider != config.provider || retry.primary.profileID != config.profileID {
                choose(retry.primary.provider, account: retry.primary.profileID)
            }
            config.model = retry.primary.model
            comparing = retry.extras
            pendingID = UUID()
            error = tr("compare.failed", outcome.failed.map { comparisonName($0.target) + ": " + $0.message }.joined(separator: "\n"))
            if !outcome.started.isEmpty { ToastCenter.shared.success(tr("compare.started", outcome.started.count)) }
        }
    }

    /// After ⌥⌘↩: the session runs in the list, and this box is a fresh draft with the same choices and the keyboard.
    private func startedInBackground() {
        started = false
        if remoteMachine == nil, ScratchProjects.isScratch(config.projectPath) {
            if let fresh = try? ScratchProjects.create(prompt: "") {
                config.projectPath = fresh
                project = ProjectInfo(path: fresh, name: (fresh as NSString).lastPathComponent, verdict: .ok,
                                      repoRoot: nil, currentBranch: nil, branches: [], defaultBase: nil,
                                      hasCommits: false, dirtyFiles: 0, isWorktree: false)
            } else {
                config.projectPath = ""
                project = nil
            }
        }
        ToastCenter.shared.success(tr("ws.new.startedInBackground"))
        focused = true
    }

    /// "Claude Code · Opus": how a model of a comparison is named in its session's title and in an error.
    private func comparisonName(_ target: ComparisonTarget) -> String {
        target.model.isEmpty ? target.provider.displayName
            : target.provider.displayName + " · " + app.modelMenuName(target.model, for: target.provider, profileID: target.profileID)
    }
}
