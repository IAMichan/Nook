import Foundation
import AppKit

/// The newer bridge tools: scheduled tasks, pull request watches, clicking and typing in Nook's browser, and asking the
/// user for a secret. The arguments and rules are checked in WorkspaceBridgeArguments and BridgePolicy; this file does
/// the work, with the same approval cards and audit entries as the other tools.
extension WorkspaceBridge {
    // MARK: Retries

    /// Runs `body` once per client_request_id: a retry gets the first answer, and a retry while the first call still
    /// waits for the user gets no second card. Refusals and failures are not remembered, so they can be tried again.
    func once(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller,
              _ body: () async throws -> BridgeRPC.ToolResult) async throws -> BridgeRPC.ToolResult {
        guard let key = BridgeRequestLedger.key(caller: caller.key, tool: tool, requestID: arguments["client_request_id"]) else {
            return try await body()
        }
        switch ledger.claim(key) {
        case .done(let answer):
            return BridgeRPC.ToolResult(text: answer)
        case .inFlight:
            return .error("The first call with this client_request_id is still waiting for the user's decision. Wait for its answer instead of calling again.")
        case .new:
            break
        }
        do {
            let result = try await body()
            if result.isError { ledger.abandon(key) } else { ledger.finish(key, answer: result.text) }
            return result
        } catch {
            ledger.abandon(key)
            throw error
        }
    }

    // MARK: Scheduled tasks

    /// The session behind a call, when Nook started it.
    func runID(_ caller: BridgeCaller) -> UUID? {
        if case .run(let id) = caller.kind { return id }
        return nil
    }

    func listScheduledTasks(_ arguments: [String: Any], _ caller: BridgeCaller) -> BridgeRPC.ToolResult {
        let store = ScheduledTaskStore.shared
        let all = BridgeArgs.bool(arguments["all"]) ?? false
        let folder = WorkspacePathPolicy.normalize(caller.directory)
        let session = runID(caller)
        let tasks = store.tasks.filter { task in
            if all { return true }
            switch task.target {
            case .newSession(let path, _, _): return !folder.isEmpty && WorkspacePathPolicy.normalize(path) == folder
            case .existingSession(let id, _): return id == session
            // Nook's own tasks belong to no folder or session: an agent sees them only when it asks for all.
            case .nook: return false
            case .workflow(_, let path): return !folder.isEmpty && WorkspacePathPolicy.normalize(path) == folder
            }
        }
        var lines = [store.isEnabled ? "Scheduled tasks are switched on."
                                     : "Scheduled tasks are switched off in Nook's settings: nothing runs until the user switches them on."]
        if tasks.isEmpty {
            lines.append(all ? "There are no scheduled tasks." : "No scheduled tasks for your folder or session (all: true lists every task).")
        }
        for task in tasks {
            lines.append(BridgeScheduleArguments.render(task, permission: store.permission(for: task.id), running: store.isRunning(task.id),
                                                           autonomy: store.autonomy(for: task.id)))
        }
        return BridgeRPC.ToolResult(text: lines.joined(separator: "\n"))
    }

    func scheduleTask(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        if case .refuse(let reason) = verdict(.scheduleTask, caller) { return .error(Self.refusal(reason)) }
        let draft: BridgeScheduleDraft
        switch BridgeScheduleArguments.create(arguments, caller: caller.permission) {
        case .failure(let error): return .error(error.message)
        case .success(let value): draft = value
        }
        let target: ScheduledTaskTarget
        switch try scheduleTarget(draft.target, fresh: draft.fresh, caller) {
        case .failure(let error): return .error(error.message)
        case .success(let value): target = value
        }
        return try await once(.scheduleTask, arguments, caller) {
            let store = ScheduledTaskStore.shared
            let task = ScheduledTask(title: draft.title, prompt: draft.prompt, rule: draft.rule, target: target,
                                     enabled: draft.enabled, createdAt: Date())
            var note = tr("bridge.approval.scheduleNote", draft.permission.rawValue)
            if !store.isEnabled { note += " " + tr("bridge.approval.scheduleOff") }
            let allowed = await ask(caller, tool: .scheduleTask, title: tr("bridge.approval.schedule", caller.agent),
                                    detail: Self.scheduleDetail(task, permission: draft.permission), note: note, danger: false,
                                    connection: context.connection)
            guard allowed else {
                audit(.scheduleTask, caller, draft.title, "niet toegestaan")
                return .error(Self.refusal(.schedule))
            }
            store.save(task, permission: draft.permission)
            audit(.scheduleTask, caller, "\(draft.title) · \(BridgeScheduleArguments.describe(draft.rule))", task.id.uuidString.lowercased())
            let saved = store.task(task.id) ?? task
            var text = "Scheduled. The user can change or remove it in Nook's settings.\n"
                + BridgeScheduleArguments.render(saved, permission: draft.permission, running: false)
            if !store.isEnabled { text += "\nScheduled tasks are switched off: it runs once the user switches them on." }
            return BridgeRPC.ToolResult(text: text)
        }
    }

    /// Where a task's runs go, from what the agent asked: a new session in a folder, its own session, or another session
    /// of the user's that Nook knows.
    private func scheduleTarget(_ wanted: BridgeScheduleDraft.Target, fresh: Bool,
                                _ caller: BridgeCaller) throws -> Result<ScheduledTaskTarget, BridgeArgumentError> {
        switch wanted {
        case .thisSession:
            guard let id = runID(caller) else {
                return .failure(BridgeArgumentError("target this_session only works in a session Nook started; use new_session with project_path."))
            }
            return .success(.existingSession(id: id, fresh: fresh))
        case .session(let id):
            guard let run = app?.workspace.run(id), !run.archived else {
                return .failure(BridgeArgumentError("No such session in Nook. Use an id from session_list."))
            }
            return .success(.existingSession(id: id, fresh: fresh))
        case .newSession(let path, let agent):
            let folder = try resolveFolder(path ?? "", caller)
            let own = runID(caller).flatMap { app?.workspace.run($0) }
            let provider: RunProvider
            if let agent {
                guard let found = RunProvider.allCases.first(where: { $0.rawValue == agent || $0.displayName.lowercased() == agent }) else {
                    return .failure(BridgeArgumentError("Unknown agent \"\(agent)\". Use claude, codex, gemini, opencode, cursor, grok or antigravity."))
                }
                provider = found
            } else {
                provider = own?.provider ?? .claude
            }
            return .success(.newSession(projectPath: folder, provider: provider.rawValue,
                                        profileID: own?.provider == provider ? own?.profileID : nil))
        }
    }

    func updateScheduledTask(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        if case .refuse(let reason) = verdict(.updateScheduledTask, caller) { return .error(Self.refusal(reason)) }
        let change: BridgeScheduleChange
        switch BridgeScheduleArguments.update(arguments, caller: caller.permission) {
        case .failure(let error): return .error(error.message)
        case .success(let value): change = value
        }
        let store = ScheduledTaskStore.shared
        guard let task = store.task(change.id) else { return .error("No such scheduled task. Use an id from list_scheduled_tasks.") }
        if change.rule != nil, task.rule.isWebhook {
            return .error("This task runs on a webhook; its schedule can only be changed in Nook's settings.")
        }
        var updated = change.applied(to: task)
        if let wanted = change.target {
            let fresh = change.fresh ?? (task.target.freshConversation)
            do {
                switch try scheduleTarget(wanted, fresh: fresh, caller) {
                case .failure(let error): return .error(error.message)
                case .success(let value): updated.target = value
                }
            } catch {
                return .error(error.localizedDescription)
            }
        } else if let fresh = change.fresh {
            guard case .existingSession(let id, _) = task.target else {
                return .error("conversation only applies to a task that posts into a session.")
            }
            updated.target = .existingSession(id: id, fresh: fresh)
        }
        let permission = change.permission ?? store.permission(for: task.id)
        let allowed = await ask(caller, tool: .updateScheduledTask, title: tr("bridge.approval.scheduleChange", caller.agent),
                                detail: Self.scheduleDetail(updated, permission: permission),
                                note: tr("bridge.approval.scheduleBefore", Self.scheduleLine(task, permission: store.permission(for: task.id))),
                                danger: false, connection: context.connection)
        guard allowed else {
            audit(.updateScheduledTask, caller, task.title, "niet toegestaan")
            return .error(Self.refusal(.schedule))
        }
        // The task may have been removed while the card was open.
        guard store.task(change.id) != nil else { return .error("The task was removed in the meantime.") }
        store.save(updated, permission: permission)
        audit(.updateScheduledTask, caller, updated.title, "gewijzigd")
        let saved = store.task(change.id) ?? updated
        return BridgeRPC.ToolResult(text: "Changed.\n" + BridgeScheduleArguments.render(saved, permission: permission, running: store.isRunning(saved.id), autonomy: store.autonomy(for: saved.id)))
    }

    func runScheduledTaskNow(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        if case .refuse(let reason) = verdict(.runScheduledTaskNow, caller) { return .error(Self.refusal(reason)) }
        guard let raw = BridgeArgs.string(arguments["task_id"]), let id = UUID(uuidString: raw) else {
            return .error("Give the task_id from list_scheduled_tasks.")
        }
        let store = ScheduledTaskStore.shared
        guard let task = store.task(id) else { return .error("No such scheduled task. Use an id from list_scheduled_tasks.") }
        // Nook's own tasks run without the switch for agent tasks, as in the list in Settings.
        guard store.mayRun(task) else { return .error("not available: scheduled tasks are switched off in Nook's settings.") }
        return try await once(.runScheduledTaskNow, arguments, caller) {
            if store.isRunning(id) { return BridgeRPC.ToolResult(text: "busy: the task is running already.") }
            let allowed = await ask(caller, tool: .runScheduledTaskNow, title: tr("bridge.approval.scheduleRun", caller.agent),
                                    detail: Self.scheduleDetail(task, permission: store.permission(for: id)),
                                    note: tr("bridge.approval.scheduleRunNote"), danger: false, connection: context.connection)
            guard allowed else {
                audit(.runScheduledTaskNow, caller, task.title, "niet toegestaan")
                return .error(Self.refusal(.schedule))
            }
            let result = store.runNow(id)
            audit(.runScheduledTaskNow, caller, task.title, "\(result)")
            switch result {
            case .started: return BridgeRPC.ToolResult(text: "started: the task runs now; list_scheduled_tasks shows how it went.")
            case .busy: return BridgeRPC.ToolResult(text: "busy: the task is running already.")
            case .notAvailable: return .error("not available: scheduled tasks are switched off, or the task is gone.")
            }
        }
    }

    /// Everything the task will do, for the approval card: what you allow is what you saw.
    private static func scheduleDetail(_ task: ScheduledTask, permission: PermissionPolicy) -> String {
        "\(task.title)\n\(scheduleLine(task, permission: permission))\n\n\(task.prompt)"
    }

    private static func scheduleLine(_ task: ScheduledTask, permission: PermissionPolicy) -> String {
        let place: String
        switch task.target {
        case .newSession(let path, let provider, _):
            place = tr("bridge.schedule.newSession", RunProvider(rawValue: provider)?.displayName ?? provider, AgentPathFormat.tilde(path))
        case .existingSession(let id, let fresh):
            place = tr("bridge.schedule.thisSession") + " (" + id.uuidString.prefix(8).lowercased() + ", "
                + tr(fresh ? "automation.sched.fresh" : "automation.sched.continue") + ")"
        case .nook:
            place = tr("automation.sched.destination.nook")
        case .workflow(let name, let path):
            place = tr("automation.sched.workflowNamed", name) + " · " + AgentPathFormat.tilde(path)
        }
        return [scheduleText(task.rule), place, permission.rawValue, tr(task.enabled ? "bridge.schedule.on" : "bridge.schedule.off")]
            .joined(separator: " · ")
    }

    private static func scheduleText(_ rule: ScheduleRule) -> String {
        switch rule {
        case .interval(let seconds):
            let minutes = max(1, seconds / 60)
            return minutes % 60 == 0 ? tr("bridge.schedule.everyHours", minutes / 60) : tr("bridge.schedule.every", minutes)
        case .fixedTime(let hour, let minute, let weekdays):
            let time = String(format: "%02d:%02d", hour, minute)
            let symbols = Calendar.current.shortWeekdaySymbols
            let days = weekdays.sorted().compactMap { (1...7).contains($0) && symbols.count == 7 ? symbols[$0 - 1] : nil }
            return days.isEmpty || days.count == 7 ? tr("bridge.schedule.daily", time)
                : tr("bridge.schedule.days", time, days.joined(separator: ", "))
        case .webhook:
            return tr("bridge.schedule.webhook")
        case .once(let at):
            return tr("automation.sched.rule.once", ScheduledTaskText.date(at))
        case .message(let trigger):
            return ScheduledTaskText.messageSummary(trigger)
        }
    }

    // MARK: Pull requests

    /// The pull request a call is about: a url, a number in a repository (the folder's own by default), or the open
    /// pull request of the caller's branch.
    /// The branch of a session on another machine, as Nook knows it (its git runs there over ssh).
    func remoteSessionBranch(_ caller: BridgeCaller) -> String? {
        guard caller.remote, let id = runID(caller) else { return nil }
        return app?.workspace.run(id)?.branch
    }

    func pullRequestURL(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> URL {
        let target: BridgePullRequestTarget.Parsed
        switch BridgePullRequestTarget.parse(arguments) {
        case .failure(let error): throw NookError(error.message)
        case .success(let value): target = value
        }
        let directory = caller.directory
        // Only a folder on this Mac is asked: a session on another machine (its folder is there) and an assistant outside
        // Nook (no folder) name the pull request, or a remote session's own branch is used.
        let local = BridgePullRequestOwnership.readsLocalFolder(directory: directory, remote: caller.remote)
        let looked = await Task.detached(priority: .userInitiated) { () -> (branch: String?, remote: RemoteRepository?) in
            guard local, let git = GitService.shared else { return (nil, nil) }
            return (git.currentBranch(directory), SourceForge.repository(remoteURL: git.remoteURL(directory)))
        }.value
        let facts = (branch: looked.branch ?? remoteSessionBranch(caller), remote: looked.remote)
        switch target {
        case .ref(let ref):
            let resolved: URL
            if let url = ref.url {
                resolved = url
            } else if let repository = ref.repository {
                // Same forge as the folder; without a remote, github.com.
                if var repo = facts.remote {
                    repo.path = repository
                    if let url = repo.pullRequestURL(number: ref.number) {
                        resolved = url
                    } else if let url = URL(string: "https://github.com/\(repository)/pull/\(ref.number)") {
                        resolved = url
                    } else {
                        throw NookError("Invalid repository.")
                    }
                } else if let url = URL(string: "https://github.com/\(repository)/pull/\(ref.number)") {
                    resolved = url
                } else {
                    throw NookError("Invalid repository.")
                }
            } else {
                guard let repo = facts.remote, let url = repo.pullRequestURL(number: ref.number) else {
                    throw NookError("This folder has no remote Nook recognises; pass url, or number with repository.")
                }
                resolved = url
            }
            let store = PullRequestStatusStore.shared
            // Prefer the canonical URL if this session already synced or watched this PR under the repository's new name.
            if let id = runID(caller), let repoPath = ref.repository ?? facts.remote?.path {
                let sync = PullRequestSync.shared
                let known = (sync.links[id] ?? []) + (sync.earlier[id] ?? []) + (sync.added[id.uuidString] ?? [])
                if let match = known.first(where: { $0.isRequest(repository: repoPath, number: ref.number) }),
                   let canonical = URL(string: match.url) {
                    return store.canonicalURL(canonical)
                }
            }
            return store.canonicalURL(resolved)
        case .current:
            if let id = runID(caller) {
                if let url = app?.workspace.openPullRequests[id] { return PullRequestStatusStore.shared.canonicalURL(url) }
                if let link = PullRequestSync.shared.links[id]?.first(where: { $0.state.isOpen }), let url = URL(string: link.url) {
                    return PullRequestStatusStore.shared.canonicalURL(url)
                }
            }
            guard let branch = facts.branch else { throw NookError("Your folder is not on a branch; pass url or number.") }
            if let link = PullRequestSync.shared.folderLinks[PullRequestSync.folderKey(path: directory, branch: branch)]?
                .first(where: { $0.state.isOpen }), let url = URL(string: link.url) {
                return PullRequestStatusStore.shared.canonicalURL(url)
            }
            if let repo = facts.remote, let found = await SourceForge.requests(repo: repo, branch: branch),
               let link = found.first(where: { $0.state.isOpen }), let url = URL(string: link.url) {
                return PullRequestStatusStore.shared.canonicalURL(url)
            }
            throw NookError("Nook found no open pull request for \(branch). Pass url or number.")
        }
    }

    /// Uses the watch Nook already has for a session (WorkspaceManager.watchPullRequest): news lands in the timeline,
    /// and what the agent can act on reaches it as a message. It is kept with the session, also across restarts.
    func watchPullRequest(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        guard let app, let id = runID(caller), let run = app.workspace.run(id) else {
            return .error("watch_pull_request works in sessions Nook started. Use get_pull_request_status to check a pull request now.")
        }
        if case .refuse(let reason) = verdict(.watchPullRequest, caller) { return .error(Self.refusal(reason)) }
        if BridgeArgs.bool(arguments["stop"]) == true {
            guard !run.prWatches.isEmpty else { return BridgeRPC.ToolResult(text: "This session was not watching a pull request.") }
            // A named pull request ends that watch; without one, all of them end.
            if case .success(.ref) = BridgePullRequestTarget.parse(arguments), let url = try? await pullRequestURL(arguments, caller) {
                app.workspace.stopWatchingPullRequest(id, url: url)
                audit(.watchPullRequest, caller, url.absoluteString, "gestopt")
                return BridgeRPC.ToolResult(text: "Stopped watching \(url.absoluteString).")
            }
            let urls = run.prWatches.map(\.url).joined(separator: ", ")
            app.workspace.watchPullRequest(id, url: nil)
            audit(.watchPullRequest, caller, urls, "gestopt")
            return BridgeRPC.ToolResult(text: "Stopped watching \(urls).")
        }
        let url = try await pullRequestURL(arguments, caller)
        guard PullRequestWatch.canWatch(url) else {
            return .error("Nook watches GitHub pull requests and GitLab merge requests; \(url.absoluteString) is neither. get_pull_request_status may still read it.")
        }
        let aliases = PullRequestStatusStore.shared.repoAliases
        if let watch = app.workspace.run(id).flatMap({ SessionBranches.watch(for: url.absoluteString, in: $0.prWatches, aliases: aliases) }),
           watch.state == "open" {
            return BridgeRPC.ToolResult(text: "Already watching \(watch.url). End your turn; Nook tells you when something needs you.")
        }
        // A finished watch of this same pull request makes way for the new one.
        app.workspace.stopWatchingPullRequest(id, url: url)
        app.workspace.watchPullRequest(id, url: url, wakeAgent: true)
        audit(.watchPullRequest, caller, url.absoluteString, "volgt")
        return BridgeRPC.ToolResult(text: "Watching \(url.absoluteString). Nook tells you when CI fails, a merge conflict appears, or a review or comment arrives; the merge and passing CI show in your timeline. End your turn now.")
    }

    func pullRequestStatus(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        let url = try await pullRequestURL(arguments, caller)
        guard let fetch = app?.workspace.pullRequestSnapshot else { return .error("Nook is not ready yet.") }
        guard let snapshot = await fetch(url) else {
            return .error("Nook could not read \(url.absoluteString). It reads GitHub pull requests with the user's GitHub connection and GitLab merge requests with the token set in Nook.")
        }
        return BridgeRPC.ToolResult(text: BridgePullRequestStatus.render(snapshot, url: url.absoluteString))
    }

    // MARK: Browser interaction

    private static let nothingOpen = "Nothing is open in Nook's browser. Open a page with browser_open first."
    /// The answer to a step after the user pressed Stop on the glowing page (`BrowserTakeoverOverlay`).
    static let stoppedByUser = "The user stopped you from driving Nook's browser (the Stop button on the page). Do not open, click or type there again; tell the user what you still wanted to do in the browser. They can allow it again on the page."

    func browserSnapshot(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        // Looking must not start the browser; a page put away out of sight comes back first.
        guard let browser = SessionBrowsers.shared.existing(for: caller), browser.pageURL != nil else { return .error(Self.nothingOpen) }
        let limit = min(400, max(1, BridgeArgs.int(arguments["limit"]) ?? 150))
        browser.agentLooks(caller.agent)
        let object = BridgeBrowserScript.result(try await browser.evaluate(BridgeBrowserScript.snapshot(limit: limit)))
        let lines = (object["lines"] as? [String]) ?? []
        var text = "# \((object["title"] as? String) ?? "")\nURL: \((object["url"] as? String) ?? "")\n\n"
        text += lines.isEmpty ? "(nothing to interact with)" : lines.joined(separator: "\n")
        if (object["more"] as? Bool) == true { text += "\n… more elements; pass a higher limit (at most 400)." }
        return BridgeRPC.ToolResult(text: text)
    }

    func browserInteract(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        guard let browser = SessionBrowsers.shared.existing(for: caller), let page = browser.pageURL else { return .error(Self.nothingOpen) }
        guard !browser.agentsStopped else {
            audit(tool, caller, page.host ?? page.absoluteString, "gestopt door gebruiker")
            return .error(Self.stoppedByUser)
        }
        let target: BridgeBrowserScript.Target
        switch BridgeBrowserScript.target(arguments) {
        case .failure(let error): return .error(error.message)
        case .success(let value): target = value
        }
        var value = ""
        if tool == .browserType {
            guard let typed = arguments["value"] as? String else { return .error("Give the value to type.") }
            value = typed
        }
        let host = page.host ?? page.absoluteString
        switch verdict(tool, caller, localPage: page.host.map(BridgeURLPolicy.isLoopback) ?? false) {
        case .refuse(let reason):
            return .error(Self.refusal(reason))
        case .ask:
            let action = tool == .browserClick ? target.summary : "\(target.summary)\n\n\(value)"
            let allowed = await ask(caller, tool: tool,
                                    title: tr(tool == .browserClick ? "bridge.approval.browserClick" : "bridge.approval.browserType", caller.agent, host),
                                    detail: "\(page.absoluteString)\n\n\(action)", note: tr("bridge.approval.browserNote"),
                                    danger: false, connection: context.connection)
            guard allowed else {
                audit(tool, caller, "\(host) · \(target.summary)", "niet toegestaan")
                return .error(Self.refusal(.needsReview))
            }
        case .allow:
            break
        }
        // Stopped while the approval waited: the step does not happen.
        guard browser.agentDrives(caller.agent) else { return .error(Self.stoppedByUser) }
        let script = tool == .browserClick ? BridgeBrowserScript.click(target)
            : BridgeBrowserScript.type(target, value: value, append: BridgeArgs.bool(arguments["append"]) ?? false,
                                       submit: BridgeArgs.bool(arguments["submit"]) ?? false)
        let object = BridgeBrowserScript.result(try await browser.evaluate(script))
        markUnseen(caller.directory, SessionTool.browser.rawValue)
        // Only where and on what: typed text can be private and never goes into the audit log.
        guard (object["ok"] as? Bool) == true else {
            audit(tool, caller, "\(host) · \(target.summary)", "mislukt")
            return .error((object["error"] as? String) ?? "Nook's browser could not do that.")
        }
        audit(tool, caller, "\(host) · \(target.summary)", "gedaan")
        // A click often starts a navigation; give it a moment so the next call sees the new page.
        try? await Task.sleep(nanoseconds: 400_000_000)
        let element = (object["element"] as? String) ?? target.summary
        let verb = tool == .browserClick ? "Clicked" : ((object["submitted"] as? Bool) == true ? "Typed into and submitted" : "Typed into")
        return BridgeRPC.ToolResult(text: "\(verb) \(element) on \(page.absoluteString). Check the result with browser_snapshot, browser_read or browser_wait_for.")
    }

    func browserWaitFor(_ arguments: [String: Any], _ caller: BridgeCaller) async -> BridgeRPC.ToolResult {
        let text = BridgeArgs.string(arguments["text"])
        let selector = BridgeArgs.string(arguments["selector"])
        guard text != nil || selector != nil else { return .error("Give the text or selector to wait for.") }
        guard let browser = SessionBrowsers.shared.existing(for: caller), browser.pageURL != nil else { return .error(Self.nothingOpen) }
        guard !browser.agentsStopped else { return .error(Self.stoppedByUser) }
        browser.agentLooks(caller.agent)
        let gone = BridgeArgs.bool(arguments["gone"]) ?? false
        let timeout = min(30, max(1, BridgeArgs.int(arguments["timeout_seconds"]) ?? 10))
        let script = BridgeBrowserScript.condition(text: text, selector: selector, gone: gone)
        let what = [text.map { "\"\($0)\"" }, selector].compactMap { $0 }.joined(separator: " and ")
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while true {
            // A page that is still loading cannot answer yet.
            if !browser.webView.isLoading, let value = try? await browser.evaluate(script) {
                let object = BridgeBrowserScript.result(value)
                if let error = object["error"] as? String { return .error(error) }
                if (object["met"] as? Bool) == true {
                    return BridgeRPC.ToolResult(text: (gone ? "Gone: " : "Found: ") + what + " on \(browser.webView.url?.absoluteString ?? "").")
                }
            }
            if browser.agentsStopped { return .error(Self.stoppedByUser) }
            if Date() >= deadline || Task.isCancelled {
                return .error("Waited \(timeout) s; \(what) \(gone ? "is still there" : "did not appear"). Check the page with browser_snapshot or browser_screenshot.")
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    // MARK: Secrets

    /// A secret by name, after the user allowed it: the value kept for agents in Nook's keychain (or the 1Password item
    /// it refers to), or one the user pastes (and may keep there). By default it goes to a private file and the agent gets
    /// only the path (`SecretFiles`), so the value never enters its transcript; with `delivery: "value"` it comes back in
    /// this call's output, and the card says so. The audit log gets the name, never the value.
    func requestSecret(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let name = BridgeSecret.name(arguments["name"]) else {
            return .error("name must be 1 to 64 letters, digits, dots, dashes or underscores, such as STRIPE_TEST_KEY.")
        }
        guard let reason = BridgeArgs.string(arguments["reason"]) else { return .error("Say in one sentence why you need it.") }
        guard let delivery = BridgeSecret.delivery(arguments["delivery"]) else {
            return .error("delivery must be \"file\" (the default: you get a path) or \"value\".")
        }
        if arguments["url"] != nil, BridgeSecret.signInURL(arguments["url"]) == nil {
            return .error("url must be an http or https address of the page where the user finds the secret.")
        }
        let signIn = BridgeSecret.signInURL(arguments["url"])
        if case .refuse(let why) = verdict(.requestSecret, caller) { return .error(Self.refusal(why)) }
        let account = BridgeSecret.account(name)
        let stored = SecretStore.read(account) != nil
        var note = tr(stored ? "bridge.approval.secretStored" : "bridge.approval.secretPaste")
        if delivery == .value { note += " " + tr("secrets.approval.valueWarning") }
        // The title the user reads: the agent's own words for it, on one line, or else the name.
        let label = BridgeArgs.string(arguments["label"])
            .flatMap { $0.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : String($0.prefix(60)) } ?? name
        let form = SecretRequestPreview(
            title: label, reason: String(reason.prefix(500)),
            promise: tr(delivery == .value ? "secrets.approval.valueWarning" : "secrets.form.file"),
            warning: delivery == .value, stored: stored)
        let (allowed, typed) = await ask(caller, tool: .requestSecret, title: tr("bridge.approval.secret", caller.agent, name),
                                         detail: "\(name)\n\n\(String(reason.prefix(500)))", note: note,
                                         danger: delivery == .value, connection: context.connection,
                                         secretName: stored ? nil : name, signInURL: signIn, secret: form)
        guard allowed else {
            audit(.requestSecret, caller, name, "niet toegestaan")
            return .error(Self.refusal(.secret))
        }
        var given = SecretStore.read(account)
        // Typed on the request itself; a request allowed elsewhere (a card, the phone) still asks for it next.
        if given == nil, let typed {
            if typed.remember { SecretStore.write(typed.value, account: account) }
            given = typed.value
        }
        if given == nil {
            guard let pasted = BridgeSecretPrompt.ask(name: name, agent: caller.agent) else {
                audit(.requestSecret, caller, name, "geannuleerd")
                return .error("The user did not give a value for \(name).")
            }
            if pasted.remember { SecretStore.write(pasted.value, account: account) }
            given = pasted.value
        }
        guard let given, !given.isEmpty else { return .error("The user did not give a value for \(name).") }
        // A 1Password reference is read now, kept in memory only for this call.
        let value: String
        do {
            value = try await SecretProviders.resolve(given)
        } catch {
            audit(.requestSecret, caller, name, "1Password: niet gelezen")
            return .error("Nook could not read \(name) from 1Password: " + ((error as? OnePassword.Failure)?.message ?? "unknown error."))
        }
        let source = SecretReference.isReference(given) ? "1Password" : stored ? "uit sleutelhanger" : "geplakt"
        switch delivery {
        case .value:
            audit(.requestSecret, caller, name, source + " · waarde")
            return BridgeRPC.ToolResult(text: BridgeSecret.envelope(name: name, value: value))
        case .file:
            let files = SecretFiles.standard
            do {
                let url = try files.write(value, name: name, scope: Self.secretScope(caller))
                scheduleSecretSweep()
                audit(.requestSecret, caller, name, source + " · bestand")
                return BridgeRPC.ToolResult(text: SecretFiles.instructions(name: name, path: url.path))
            } catch {
                audit(.requestSecret, caller, name, "bestand mislukt")
                return .error("Nook could not write the private file for \(name). Ask the user to check Nook's support folder.")
            }
        }
    }

    /// The folder of a caller's secret files: the session Nook runs, or the folder an agent you started works in.
    static func secretScope(_ caller: BridgeCaller) -> String {
        if case .run(let id) = caller.kind { return id.uuidString }
        return SecretFiles.folderScope(caller.directory)
    }
}

/// Where you paste a secret an agent asked for and Nook does not keep yet: a secure field, never shown, never logged.
@MainActor
enum BridgeSecretPrompt {
    /// `title` and `detail` replace the general words where the value goes elsewhere (sudo's password goes to sudo, not
    /// to the agent).
    static func ask(name: String, agent: String, keepable: Bool = true, title: String? = nil,
                    detail: String? = nil) -> (value: String, remember: Bool)? {
        let alert = NSAlert()
        alert.messageText = title ?? tr("bridge.secret.prompt.title", name)
        alert.informativeText = detail ?? tr("bridge.secret.prompt.detail", agent)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = name
        alert.accessoryView = field
        alert.addButton(withTitle: tr("bridge.secret.prompt.give"))
        alert.addButton(withTitle: tr("button.cancel"))
        alert.showsSuppressionButton = keepable
        alert.suppressionButton?.title = tr("bridge.secret.prompt.remember")
        alert.suppressionButton?.state = .off
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runAboveNotch() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return (value, keepable && alert.suppressionButton?.state == .on)
    }
}
