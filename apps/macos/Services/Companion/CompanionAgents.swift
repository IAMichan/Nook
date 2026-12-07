import Foundation

/// What the iPhone sees besides Workspace sessions: agents running in a terminal on the Mac (through their hooks) and
/// requests through Nook's workspace bridge. Their permission requests reach the phone as pushes and in its list, where
/// they can be denied, and the low-risk ones allowed (`CompanionPolicy`), like a Workspace session's. The phone reads
/// their conversation from the agent's own transcript, as the Mac does, and answers the ones the Mac can answer
/// (`AppModel.canReply`) the same way; it cannot stop them.
@MainActor
enum CompanionAgents {
    static let terminalPrefix = "terminal:"
    static let bridgePrefix = "bridge:"

    /// The phone's session id for a request that is not a Workspace session's (those use the run's id); nil for those.
    static func sessionID(_ approval: AgentApproval, hub: AgentHub) -> String? {
        switch approval.origin {
        case .hook(let requestID):
            guard let key = hub.approvals.first(where: { $0.id == requestID })?.sessionKey else { return nil }
            return terminalPrefix + key
        case .bridge(let requestID):
            return bridgePrefix + requestID
        case .run:
            return nil
        }
    }

    static func handles(_ session: String) -> Bool {
        session.hasPrefix(terminalPrefix) || session.hasPrefix(bridgePrefix)
    }

    /// Allowed from the phone when low risk, or for any approval when the phone has `CompanionScope.fullControl`.
    static func canAllow(_ approval: AgentApproval, fullControl: Bool = false) -> Bool {
        if fullControl { return true }
        guard !approval.danger else { return false }
        return CompanionPolicy.canAllow(tool: approval.tool, commandIsSafe: CommandRisk.assess(approval.command).level == .safe)
    }

    /// The phone allows or denies a request; nil when it was decided, else why not.
    /// `always`: "Always allow" (`CompanionRequest.decision`), where the agent can remember it.
    static func decide(_ app: AppModel, session: String, item: String, allow: Bool, always: Bool = false,
                       fullControl: Bool = false, reason: String = "") -> CompanionError? {
        guard let approval = app.approvals.pending.first(where: { $0.id == item && sessionID($0, hub: app.hub) == session }) else {
            return .unknownItem
        }
        if allow, !canAllow(approval, fullControl: fullControl) { return .notAllowedFromPhone }
        app.approvals.decide(approval, allow ? (always && approval.canAlways ? .always : .allow) : .deny, source: .phone, reason: reason)
        return nil
    }

    /// Terminal sessions (newest first) and bridge requests, each with what waits on you. `unseen` says whether a
    /// session that finished at a time is news to you (`CompanionServer.unseen`): it reads as done (`ready`) then.
    static func digests(_ app: AppModel, fullControl: Bool = false, unseen: (String, Date) -> Bool = { _, _ in false }) -> [SessionDigest] {
        let hub = app.hub
        var waiting: [String: [AgentApproval]] = [:]
        for approval in app.approvals.pending {
            guard let id = sessionID(approval, hub: hub) else { continue }
            waiting[id, default: []].append(approval)
        }
        var digests: [SessionDigest] = []
        let sessions = hub.sessions.filter { !$0.isDetected }
            .sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }.prefix(15)
        for session in sessions {
            let id = terminalPrefix + session.id
            let items = waiting.removeValue(forKey: id) ?? []
            let folder = session.cwd.isEmpty ? session.project : (session.cwd as NSString).lastPathComponent
            let updated = session.updated ?? session.started ?? Date()
            let done = session.status == .done && unseen(id, updated)
            var actions: [SessionAction] = app.canEnd(session) ? [.end] : []
            if done { actions.append(.markRead) }
            digests.append(SessionDigest(
                id: id, title: CompanionPolicy.excerpt(session.project), agent: session.name,
                attention: attention(session.status, approvals: !items.isEmpty, unseen: done),
                folder: folder, branch: nil,
                updated: updated.timeIntervalSince1970,
                excerpt: CompanionPolicy.excerpt(session.summary), items: items.map { item($0, fullControl: fullControl) },
                canSend: app.canReply(to: session),
                actions: actions.map(\.rawValue),
                // Grouped as the Mac's Agents list groups it: a worktree under its repository.
                project: session.cwd.isEmpty ? session.project
                    : InboxProject.key(folder: AgentHub.projectName(session.cwd), path: session.cwd)
            ))
        }
        // Bridge requests, and any request whose terminal session is not in the list, newest first (a dictionary has no order).
        let rest = waiting.sorted { ($0.value.last?.created ?? .distantPast) > ($1.value.last?.created ?? .distantPast) }
        for (id, approvals) in rest {
            guard let first = approvals.first else { continue }
            digests.append(SessionDigest(
                id: id, title: CompanionPolicy.excerpt(first.project), agent: first.agentName, attention: "approval",
                folder: first.project, branch: nil, updated: first.created.timeIntervalSince1970, excerpt: "",
                items: approvals.map { item($0, fullControl: fullControl) }, canSend: false
            ))
        }
        return digests
    }

    /// The conversation of a terminal session from its transcript, as the Mac shows it (`AgentTranscript`): your
    /// messages, the agent's answers, and each step it took; its reasoning is left out, as for a Workspace session.
    /// Nil for a session that is gone or has no transcript.
    /// `before`: the page of entries older than that one (`CompanionFeature.fullTranscript`) instead of the newest.
    static func timeline(_ app: AppModel, session: String, before: String? = nil) async -> [TimelineEntry]? {
        guard let messages = await messages(app, session: session) else { return nil }
        let all = entries(messages, limit: nil)
        guard let before else { return Array(all.suffix(200)) }
        guard let index = all.firstIndex(where: { $0.id == before }) else { return [] }
        return Array(all[..<index].suffix(200))
    }

    /// One entry of a terminal session's conversation in full (`CompanionOp.entry`); nil when it is not there.
    static func fullText(_ app: AppModel, session: String, entry: String) async -> String? {
        guard let messages = await messages(app, session: session),
              let message = messages.first(where: { $0.id == entry }) else { return nil }
        return message.text
    }

    private static func messages(_ app: AppModel, session: String) async -> [AgentChatMessage]? {
        guard session.hasPrefix(terminalPrefix) else { return nil }
        let key = String(session.dropFirst(terminalPrefix.count))
        guard let agent = app.hub.sessions.first(where: { $0.id == key }), !agent.transcriptPath.isEmpty else { return nil }
        let path = agent.transcriptPath
        return await Task.detached(priority: .utility) { AgentTranscript.recent(path: path) }.value
    }

    static func entries(_ messages: [AgentChatMessage], limit: Int? = 200) -> [TimelineEntry] {
        var entries: [TimelineEntry] = []
        for message in messages {
            let date = (message.date ?? Date()).timeIntervalSince1970
            switch message.kind {
            case .user, .assistant:
                let text = CompanionPolicy.clip(message.text)
                guard !text.isEmpty else { continue }
                entries.append(TimelineEntry(id: message.id, kind: message.kind == .user ? .user : .assistant, text: text,
                                             detail: nil, date: date, failed: false,
                                             clipped: CompanionPolicy.wasClipped(text) ? true : nil))
            case .tools:
                for step in message.steps {
                    entries.append(TimelineEntry(id: message.id + ":" + step.id, kind: .tool,
                                                 text: CompanionPolicy.clip(step.summary, limit: 240),
                                                 detail: CompanionPolicy.clip(McpToolName(step.name)?.label ?? step.name, limit: 120), date: date,
                                                 failed: step.state == .failed,
                                                 // What it gave back, or why it failed, or the edit's patch: what it opens to.
                                                 output: TimelineEntry.outputTail(step.output ?? step.error ?? step.patch)))
                }
            case .notice:
                // An error or a usage limit shows as one on the phone; a compaction as a quiet note.
                let failed: Bool
                if case .compacted = message.notice { failed = false } else { failed = true }
                let text = CompanionPolicy.clip(message.text.isEmpty ? tr("agents.notice.compacted") : message.text)
                entries.append(TimelineEntry(id: message.id, kind: failed ? .error : .notice, text: text,
                                             detail: failed ? nil : TimelineEntry.compacted, date: date, failed: failed))
            case .thinking:
                continue
            }
        }
        return limit.map { Array(entries.suffix($0)) } ?? entries
    }

    /// Ends a terminal session's process, as the Mac's End session does; nil when it ended.
    static func end(_ app: AppModel, session: String) -> CompanionError? {
        guard session.hasPrefix(terminalPrefix) else { return .notAllowedFromPhone }
        let key = String(session.dropFirst(terminalPrefix.count))
        guard let agent = app.hub.sessions.first(where: { $0.id == key }) else { return .unknownSession }
        guard app.canEnd(agent) else { return .notAllowedFromPhone }
        do {
            try app.endSession(agent)
            return nil
        } catch {
            return .failed
        }
    }

    /// Sends a message to a terminal session the way the Mac answers it (`AppModel.reply`); nil when it went out.
    static func send(_ app: AppModel, session: String, text: String) async -> CompanionError? {
        guard session.hasPrefix(terminalPrefix) else { return .notAllowedFromPhone }
        let key = String(session.dropFirst(terminalPrefix.count))
        guard let agent = app.hub.sessions.first(where: { $0.id == key }) else { return .unknownSession }
        guard app.canReply(to: agent) else { return .notAllowedFromPhone }
        do {
            try await app.reply(to: agent, message: text)
            return nil
        } catch {
            return .notAllowedFromPhone
        }
    }

    private static func item(_ approval: AgentApproval, fullControl: Bool = false) -> SessionDigest.Item {
        let allow = canAllow(approval, fullControl: fullControl)
        var item = SessionDigest.Item(id: approval.id, kind: .approval, title: CompanionPolicy.excerpt(approval.command),
                                      detail: CompanionPolicy.excerpt(approval.tool), canAllow: allow, options: [])
        // "Always allow" where the agent can remember it, and only for what the phone may allow at all.
        item.canAlways = allow && approval.canAlways ? true : nil
        return item
    }

    /// `AgentAttention`'s words, which the phone shows.
    /// `unseen`: done after you last looked, which the Mac's list shows as done in green (`ready`).
    private static func attention(_ status: AgentStatus, approvals: Bool, unseen: Bool = false) -> String {
        if approvals { return "approval" }
        switch status {
        case .running: return "working"
        case .waiting: return "input"
        case .failed: return "failed"
        case .done: return unseen ? "ready" : "finished"
        case .detected: return "idle"
        }
    }
}
