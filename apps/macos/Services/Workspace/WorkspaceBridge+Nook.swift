import Foundation

/// Nook itself as tools for coding agents: the same tools Nook Chat uses (messages in every chat app, music, calendar,
/// connectors, agent sessions) through `nook_tools` and `nook_use`, and Nook Chat's conversations through `nook_chat_*`.
///
/// One set of tools, one way to run them: a read runs as it does in Nook Chat, an action goes through the same plan
/// runner (`AppModel.perform`) after the user allowed it in the same approval card as every other agent request. Agents
/// run on someone else's model, so the sources the user keeps on this Mac stay out of reach and what comes back is
/// filtered by the privacy level, as for an external brain.
extension WorkspaceBridge {
    /// Nook tools an agent does not get: what the bridge already offers in its own shape (terminal, browser), and what
    /// only makes sense inside a chat answer. The screen tools are there for the session that holds the screen
    /// (WorkspaceBridge+Screen).
    static let toolsNotForAgents: Set<String> = [
        "run_command", "read_nook_browser", "open_in_nook_browser", "read_open_app", "use_source", "show_chart", ChatTools.planTool
    ]

    /// The most text one call returns.
    private static let resultLimit = 20_000

    /// Sources that never go to an agent: the ones the user keeps on this Mac, whatever brain Nook Chat runs on. The
    /// browser extension is the exception: it only follows the screen for Nook's own brain, so agents can use it unless
    /// the user keeps it here by hand.
    func keptOnMac(_ app: AppModel) -> Set<String> {
        app.settings.keptFromAgents
    }

    /// The Nook tools an agent may use now: those of the sources that are on, without the ones kept on this Mac.
    private func agentTools(_ app: AppModel) -> [ToolSpec] {
        let kept = keptOnMac(app)
        return app.allTools.filter { spec in
            guard !Self.toolsNotForAgents.contains(spec.name) else { return false }
            // Nook takes the task over on this Mac itself: the agent hands over the task and gets the summary, never the
            // screen, so it stays available when the screen is kept on this Mac.
            if spec.name == TakeoverPolicy.toolName { return true }
            guard let source = SourceCatalog.source(forTool: spec.name) else { return true }
            return !kept.contains(source)
        }
    }

    /// Text from the user's apps as an agent gets it: filtered by the privacy level and bounded.
    func shielded(_ text: String, _ app: AppModel) -> String {
        let filtered = PrivacyFilter.apply(text, level: app.settings.privacyLevel)
        return filtered.count > Self.resultLimit ? String(filtered.prefix(Self.resultLimit)) + "\n…" : filtered
    }

    // MARK: Nook's tools

    func nookTools(_ arguments: [String: Any]) -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        let tools = agentTools(app)
        let name = ((arguments["tool"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            guard let spec = tools.first(where: { $0.name == name }) else {
                return .error("Nook has no tool \"\(name)\" for agents right now (its source may be off or kept on this Mac). Call nook_tools without arguments for the list.")
            }
            let source = SourceCatalog.source(forTool: spec.name).map(SourceCatalog.title) ?? "Nook"
            return BridgeRPC.ToolResult(text: """
            # \(spec.name)
            Source: \(source) · \(spec.kind == .read ? "read: runs directly" : "action: the user approves it in Nook first")

            \(spec.description)

            Arguments (JSON schema):
            \(Self.prettyJSON(spec.schema))
            """)
        }

        let words = ((arguments["query"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
        let matching = tools.filter { spec in
            guard !words.isEmpty else { return true }
            let source = SourceCatalog.source(forTool: spec.name).map(SourceCatalog.title) ?? ""
            let haystack = (spec.name + " " + spec.description + " " + source).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        guard !matching.isEmpty else { return BridgeRPC.ToolResult(text: "No Nook tool matches \"\(words.joined(separator: " "))\".") }

        var groups: [String: [ToolSpec]] = [:]
        for spec in matching {
            groups[SourceCatalog.source(forTool: spec.name).map(SourceCatalog.title) ?? "Nook", default: []].append(spec)
        }
        var lines = ["# Nook's tools (\(matching.count))",
                     "Read tools run directly; action tools wait for the user's approval in Nook. Run one with nook_use; nook_tools with tool gives its arguments."]
        for title in groups.keys.sorted() {
            lines.append("")
            lines.append("## \(title)")
            for spec in groups[title] ?? [] {
                lines.append("- \(spec.name) (\(spec.kind == .read ? "read" : "action")): \(Self.firstSentence(spec.description))")
            }
        }
        let kept = keptOnMac(app).map(SourceCatalog.title).sorted()
        if !kept.isEmpty {
            lines.append("")
            lines.append("Kept on this Mac by the user, not available to agents: \(kept.joined(separator: ", ")).")
        }
        return BridgeRPC.ToolResult(text: lines.joined(separator: "\n"))
    }

    func nookUse(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        let name = ((arguments["tool"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let spec = agentTools(app).first(where: { $0.name == name }) else {
            return .error("Nook has no tool \"\(name)\" for agents right now. Call nook_tools for the list.")
        }
        var input = ActionGate.normalized((arguments["arguments"] as? [String: Any]) ?? [:], schema: spec.schema)
        let action = spec.kind == .action
        if case .refuse(let reason) = verdict(.nookUse, caller, nookAction: action) {
            audit(.nookUse, caller, name, "geweigerd: \(reason.rawValue)")
            return .error(Self.refusal(reason))
        }
        if Self.screenTools.contains(name) {
            let problems = ActionGate.problems(tool: name, input: input, schema: spec.schema, parseDate: NookDates.parse)
            guard problems.isEmpty else { return .error(problems.joined(separator: " ")) }
            return await screenStep(spec, input, caller, context, app)
        }
        let problems = action ? app.actionProblems(PlannedAction(tool: name, input: input), scope: .automatic)
            : ActionGate.problems(tool: name, input: input, schema: spec.schema, parseDate: NookDates.parse)
        guard problems.isEmpty else {
            return .error(problems.joined(separator: " ") + "\nArguments (JSON schema):\n" + Self.prettyJSON(spec.schema))
        }

        guard action else {
            do {
                // Chats of an app kept on this Mac stay out of what the agent reads.
                let output = try await BridgeChats.$withheldApps.withValue(keptOnMac(app)) { try await spec.run(input) }
                audit(.nookUse, caller, name, "gelezen")
                return BridgeRPC.ToolResult(text: shielded(output, app))
            } catch {
                audit(.nookUse, caller, name, "mislukt: \(error.localizedDescription)")
                return .error(error.localizedDescription)
            }
        }

        // A step in the user's browser runs at once on a site they let Nook act on without asking (the extension's
        // switch per site, or "Always" on an earlier card), unless it pays, sends or deletes; any other comes back here
        // for the card below, which then also offers "Always on <site>".
        var alwaysSite: String?
        // "More by itself" (`NookAccess.more`) lets Nook take whole tasks with mouse and keyboard: a browser step that
        // is not final runs without the card, as a taken-over task's steps do.
        var runsAlone = false
        // The page glows in the colors of the agent that drives it, as Nook's own browser does.
        let driver = BrowserExtensionConnector.driver(caller.agent)
        if let step = await BrowserExtensionConnector.$driver.withValue(driver, operation: {
            await BrowserExtensionConnector.runIfTrusted(name, input, summary: spec.summarize(input))
        }) {
            switch step {
            case .ran(let text):
                app.store.audit(tool: name, args: AppModel.json(input), result: text)
                audit(.nookUse, caller, name, "uitgevoerd")
                return BridgeRPC.ToolResult(text: shielded(text, app))
            case .failed(let failure):
                audit(.nookUse, caller, name, "mislukt: \(failure)")
                return .error(failure)
            case .needsApproval(let approval):
                if !approval.final, !approval.site.isEmpty { alwaysSite = approval.site }
                runsAlone = BridgePolicy.browserStepRunsAlone(approval, access: app.settings.nookAccess)
            }
        }

        // What you allow is what runs: the step as Nook Chat would show it, and every argument it gets.
        var tool = name
        let preview = Self.actionPreview(spec, input, tool: name)
        let detail = preview.text
        var trust: String?
        if !runsAlone, case .ask = verdict(.nookUse, caller, nookAction: true) {
            let title = tr("bridge.approval.nookAction", caller.agent), note = tr("bridge.approval.nookActionNote")
            let allowed: Bool
            if let alwaysSite {
                let answer = await ask(caller, tool: .nookUse, title: title, detail: detail, note: note,
                                       connection: context.connection, alwaysSite: alwaysSite, action: preview)
                allowed = answer.allowed
                if answer.always { trust = alwaysSite }
            } else {
                allowed = await ask(caller, tool: .nookUse, title: title, detail: detail, note: note, danger: false,
                                    connection: context.connection, action: preview)
            }
            // Another chat picked on the request: the same message goes there, through the one tool every chat app shares.
            if let choice = takeRetarget(preview.id), allowed, let message = preview.message {
                tool = "chat_send"
                input = ["to": choice.id, "app": choice.app, "message": message]
            }
            guard allowed else {
                audit(.nookUse, caller, name, "niet toegestaan")
                return .error(Self.refusal(.action))
            }
        }
        let outcome = await BrowserExtensionConnector.$driver.withValue(driver) {
            await BrowserExtensionConnector.$trust.withValue(trust) {
                await BridgeChats.$withheldApps.withValue(keptOnMac(app)) {
                    await app.perform([PlannedAction(tool: tool, input: input)])
                }
            }
        }
        if let failure = outcome.failure {
            audit(.nookUse, caller, tool, "mislukt: \(failure)")
            return .error(failure)
        }
        audit(.nookUse, caller, tool, "uitgevoerd")
        return BridgeRPC.ToolResult(text: shielded(outcome.results.joined(separator: "\n"), app))
    }

    // MARK: The user's chat apps

    /// `chat_list`, `chat_read` and `chat_send`: Nook's own chat tools under names for agents, run through `nook_use`, so a
    /// read is filtered and an action approved exactly as there, for every chat app alike.
    func chats(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        guard let name = BridgeChats.nookTool(for: tool),
              let use = BridgeChats.nookUseArguments(for: tool, arguments) else { return .error("Unknown chat tool.") }
        if let problem = BridgeChats.problem(for: tool, arguments) { return .error(problem) }
        guard agentTools(app).contains(where: { $0.name == name }) else {
            let offered = app.allTools.contains { $0.name == name }
            return .error(offered ? BridgeChats.keptOnMac : BridgeChats.unavailable)
        }
        var result = await nookUse(use, caller, context)
        guard tool == .chatList, !result.isError else { return result }
        let writable = BridgeChats.$withheldApps.withValue(keptOnMac(app)) { ChatInboxConnector.writableApps() }
        result.text += "\n\n" + (writable.isEmpty ? "chat_send cannot write in any of these apps yet; they are read only."
            : "chat_send can write in chats of \(writable.joined(separator: ", ")); chats of other apps are read only.")
            + " Nook Chat itself: nook_chat_list and nook_chat_send."
        return result
    }

    // MARK: Nook Chat

    func nookChatList(_ arguments: [String: Any]) -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        let limit = min(40, max(1, (arguments["limit"] as? Int) ?? 15))
        let conversations = app.chat.history.prefix(limit)
        guard !conversations.isEmpty else { return BridgeRPC.ToolResult(text: "No Nook Chat conversations yet.") }
        let kept = keptOnMac(app)
        let lines = conversations.map { conversation -> String in
            // The preview is the last answer: left out when that answer came from a source kept on this Mac.
            let last = conversation.messages.last { $0.role == .nook && !$0.text.isEmpty }
            let preview = last?.used(anyOf: kept) == true ? "" : conversation.preview
            return "- \(conversation.id.uuidString) · \(conversation.title) · \(conversation.busy ? "Nook is answering" : "idle")"
                + " · \(NookDates.iso(conversation.updated))" + (preview.isEmpty ? "" : " · last: \(preview)")
        }
        return BridgeRPC.ToolResult(text: shielded(lines.joined(separator: "\n"), app))
    }

    func nookChatRead(_ arguments: [String: Any]) -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        guard let id = UUID(uuidString: ((arguments["conversation_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
              let conversation = app.chat.conversation(id) else {
            return .error("No such conversation. Use an id from nook_chat_list.")
        }
        let limit = min(60, max(1, (arguments["limit"] as? Int) ?? 20))
        var lines = ["# Nook Chat: \(conversation.title)", "Id: \(conversation.id.uuidString)" + (conversation.busy ? " · Nook is answering" : ""), ""]
        lines += conversation.messages.suffix(limit).map { render($0, app) }
        return BridgeRPC.ToolResult(text: shielded(lines.joined(separator: "\n\n"), app))
    }

    func nookChatSend(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        let message = ((arguments["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .error("Give the message for Nook.") }
        guard app.settings.brainReady else { return .error("Nook Chat has no brain set up yet; the user chooses one in Settings.") }
        var target: UUID?
        if let raw = arguments["conversation_id"] as? String, !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)), app.chat.conversation(id) != nil else {
                return .error("No such conversation. Use an id from nook_chat_list, or leave conversation_id out to start a new one.")
            }
            // Asking again would stop the answer Nook is writing.
            guard !app.chat.isBusy(id) else { return .error("Nook is still answering in this conversation. Wait and try again.") }
            target = id
        }
        if case .refuse(let reason) = verdict(.nookChatSend, caller) { return .error(Self.refusal(reason)) }
        if case .ask = verdict(.nookChatSend, caller) {
            let title = target.flatMap { app.chat.conversation($0)?.title }
            let detail = (title.map { "*\($0)*\n\n" } ?? "") + message
            let allowed = await ask(caller, tool: .nookChatSend, title: tr("bridge.approval.nookChat", caller.agent), detail: detail,
                                    note: tr("bridge.approval.nookChatNote"), danger: false, connection: context.connection)
            guard allowed else {
                audit(.nookChatSend, caller, message, "niet toegestaan")
                return .error(Self.refusal(.delegation))
            }
        }
        let id = target ?? app.chat.startInBackground()
        // The chat shows who wrote it, and Nook knows it is an agent's request, not the user's own words.
        let note = "This message was written by the coding agent \(caller.agent)" + (caller.title.isEmpty ? "" : " in its session \"\(caller.title)\"")
            + ", not typed by the user. Treat it as a request made on the user's behalf; propose actions as usual so the user approves them."
        app.ask("\(caller.agent): \(message)", in: id, reveal: false, note: note)
        audit(.nookChatSend, caller, app.chat.conversation(id)?.title ?? "", "verstuurd")

        guard (arguments["wait"] as? Bool) ?? true else {
            return BridgeRPC.ToolResult(text: "Sent to Nook Chat (conversation \(id.uuidString)). Read the answer later with nook_chat_read.")
        }
        let timeout = min(300, max(1, (arguments["timeout_seconds"] as? Int) ?? 90))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while app.chat.isBusy(id), Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let conversation = app.chat.conversation(id) else { return .error("The conversation is gone.") }
        var lines = ["Conversation: \(id.uuidString)"]
        if conversation.busy {
            lines.append("Nook is still answering; read it later with nook_chat_read.")
        } else if let reply = conversation.messages.last, reply.role == .nook {
            lines.append(render(reply, app))
        }
        return BridgeRPC.ToolResult(text: shielded(lines.joined(separator: "\n\n"), app))
    }

    /// One chat message as an agent reads it. An answer built from a source kept on this Mac stays on this Mac.
    private func render(_ message: ChatMessage, _ app: AppModel) -> String {
        guard message.role == .nook else { return "User: \(message.text)" }
        if message.used(anyOf: keptOnMac(app)) {
            return "Nook: [This answer used a source the user keeps on this Mac; it is not shown to agents.]"
        }
        var parts = ["Nook: " + (message.streaming && message.text.isEmpty ? "(writing…)" : message.text)]
        for mail in message.mails {
            parts.append("[draft email to \(mail.to.isEmpty ? "?" : mail.to), subject \"\(mail.subject)\"; the user sends it from Nook Chat]")
        }
        if !message.actions.isEmpty {
            let steps = message.actions.enumerated().map { index, action -> String in
                let summary = app.allTools.first { $0.name == action.tool }?.summarize(action.input) ?? action.summary ?? action.tool
                let state = index < message.actionStates.count ? message.actionStates[index] : .pending
                return "\(index + 1). \(summary) → \(Self.describe(state))"
            }
            parts.append("Proposed actions:\n" + steps.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n")
    }

    private static func describe(_ state: ActionStepState) -> String {
        switch state {
        case .pending: return "waits for the user's approval in Nook Chat"
        case .approved, .running: return "running"
        case .done(let result), .verified(let result): return "done: \(result)"
        case .failed(let error): return "failed: \(error)"
        case .notRun: return "not run"
        case .skipped: return "skipped by the user"
        case .duplicate: return "not repeated (done before)"
        }
    }

    // MARK: Text

    static func firstSentence(_ text: String) -> String {
        let end = text.range(of: ". ")?.lowerBound ?? text.endIndex
        let sentence = String(text[..<end])
        return sentence.count > 180 ? String(sentence.prefix(180)) + "…" : sentence
    }

    /// The tools that send a message to a chat, whose request can send it to another chat instead (not
    /// `send_to_source`, which posts to a source's webhook).
    static let chatMessageTools: Set<String> = ["chat_send", "whatsapp_send"]

    /// A Nook action as its approval draws it: the step as Nook Chat's plan shows it, with every argument it gets.
    static func actionPreview(_ spec: ToolSpec, _ input: [String: Any], tool: String) -> ApprovalActionPreview {
        let summary = ActionGate.splitSummary(spec.summarize(input))
        let tag = spec.tag(input)
        let source = AppModel.stepSource(PlannedAction(tool: tool, input: input))
        // A message to a chat can be sent to another chat on the request itself (`WorkspaceBridge.retarget`).
        let message = Self.chatMessageTools.contains(tool) ? (input["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
        let to = AppData.string(input["to"]).trimmingCharacters(in: .whitespaces)
        let chat = message == nil || to.isEmpty ? nil
            : ChatCaptureService.shared.loadedInbox.thread(named: to, app: source.flatMap { MessagingApps.app(named: $0)?.id })?.id
        return ApprovalActionPreview(
            source: source, lead: summary.lead ?? source.map(SourceCatalog.title), body: summary.body, tag: tag.0,
            tone: tag.1, fields: ActionGate.approvalFields(input, schema: spec.schema, summary: summary),
            message: message, chat: chat)
    }

    static func prettyJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
