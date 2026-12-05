import Foundation

// Codex through `codex app-server`: one long-lived process per session speaking newline-delimited
// JSON-RPC over stdin/stdout. Compared with one `codex exec --json` per turn this gives approvals and questions in Nook,
// steering a running turn, live reasoning and command output, and the context window.
// Message shapes follow the schema Codex generates itself. Everything in this file depends only
// on Foundation so tests can use it independently.

/// A JSON-RPC id as Codex sends it: a number or a string.
enum RPCID: Hashable, Sendable {
    case int(Int)
    case string(String)

    init?(_ value: Any?) {
        if let text = value as? String { self = .string(text) }
        else if let number = value as? NSNumber { self = .int(number.intValue) }
        else { return nil }
    }

    var json: Any {
        switch self {
        case .int(let value): return value
        case .string(let value): return value
        }
    }

    /// For use in Nook's own ids ("codex-7").
    var text: String {
        switch self {
        case .int(let value): return String(value)
        case .string(let value): return value
        }
    }
}

/// One line from `codex app-server`.
enum CodexRPCMessage: Equatable {
    case response(id: Int, result: JSONBox?, error: String?)
    case notification(method: String, params: JSONBox)
    case request(id: RPCID, method: String, params: JSONBox)
}

/// A question an agent asks you (Codex `item/tool/requestUserInput`, Claude Code's AskUserQuestion), one or more at a time.
struct RunQuestion: Codable, Equatable, Sendable {
    var id: String
    var header: String
    var question: String
    var options: [RunQuestionOption]
    var multiSelect: Bool
    /// The agent accepts an answer of your own besides the options.
    var allowsOther: Bool

    init(id: String, header: String, question: String, options: [RunQuestionOption], multiSelect: Bool, allowsOther: Bool) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
        self.allowsOther = allowsOther
    }

    /// Saved with its session (`SavedQuestion`): what a later Nook leaves out reads as empty, so the session still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        header = try c.decodeIfPresent(String.self, forKey: .header) ?? ""
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        options = try c.decodeIfPresent([RunQuestionOption].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        allowsOther = try c.decodeIfPresent(Bool.self, forKey: .allowsOther) ?? true
    }
}

struct RunQuestionOption: Codable, Equatable, Sendable {
    var label: String
    var description: String
    /// A mock-up or code snippet shown under the option in the code font (`QuestionPreview`); only Claude Code sends
    /// one, empty otherwise.
    var preview: String = ""

    init(label: String, description: String, preview: String = "") {
        self.label = label
        self.description = description
        self.preview = preview
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
    }
}

/// The preview an option of Claude Code's AskUserQuestion can carry (`options[].preview`, Markdown: a mock-up, a code
/// snippet, an ASCII layout). Every question view shows it under its option in the code font (`QuestionOptionPreview`);
/// the agents that send no previews (Codex, Pi, the ACP agents) simply leave it empty.
enum QuestionPreview {
    /// The most of a preview that is kept: enough for a screen-sized mock-up, not a whole file.
    static let characterLimit = 4_000

    /// An option's preview as it came, trimmed and cut at `characterLimit`; empty when there is none.
    static func read(_ option: [String: Any]) -> String {
        guard let raw = option["preview"] as? String else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > characterLimit ? String(trimmed.prefix(characterLimit)) + "…" : trimmed
    }

    /// The preview as it shows in the code font: a code fence around the whole of it is taken off (the box already
    /// reads as code), trailing spaces of each line too; the layout of the lines stays as it is.
    static func display(_ preview: String) -> String {
        var lines = preview.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        if lines.count >= 2, lines[0].hasPrefix("```"), lines[lines.count - 1].trimmingCharacters(in: .whitespaces) == "```" {
            lines = Array(lines.dropFirst().dropLast())
        }
        return lines.map { line in
            var line = line
            while line.last == " " || line.last == "\t" { line.removeLast() }
            return line
        }.joined(separator: "\n")
    }

    /// Claude Code's `annotations` (keyed by question text): the preview of the option chosen on each question, for
    /// a single choice only (several chosen options have no one preview). Empty when none of them had one.
    static func annotations(_ questions: [(question: String, options: [(label: String, preview: String)], chosen: [String])]) -> [String: Any] {
        var result: [String: Any] = [:]
        for entry in questions where entry.chosen.count == 1 {
            guard let option = entry.options.first(where: { $0.label == entry.chosen[0] }), !option.preview.isEmpty else { continue }
            result[entry.question] = ["preview": option.preview]
        }
        return result
    }
}

/// Codex asks permission for a command or a file change.
struct CodexApprovalRequest: Equatable, Sendable {
    /// `mcpTool`: an MCP server asks (`mcpServer/elicitation/request`) whether a tool may run, or to confirm something.
    enum Kind: String, Sendable { case command, fileChange, legacyCommand, legacyPatch, mcpTool }

    var rpcID: RPCID
    var kind: Kind
    var itemID: String
    var command: String
    var cwd: String
    var reason: String
    /// For `mcpTool`: the server, the tool (empty for a plain confirmation), the arguments Codex shows, and whether
    /// Codex can remember the answer for this session.
    var server = ""
    var tool = ""
    var arguments: [String: String] = [:]
    var canRemember = false
}

/// Token counts Codex reports for the thread: the last model call, the running total, and the model's window.
struct CodexTokenUsage: Equatable, Sendable {
    var last: TokenCounts
    var total: TokenCounts
    var contextWindow: Int?
}

/// Building and reading the messages. Nothing runs here.
enum CodexRPC {
    static let clientName = "nook"

    static func parse(_ line: String) -> CodexRPCMessage? {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let method = object["method"] as? String {
            let params = JSONBox(object["params"] ?? [String: Any]())
            if let id = RPCID(object["id"]) { return .request(id: id, method: method, params: params) }
            return .notification(method: method, params: params)
        }
        guard case .int(let id)? = RPCID(object["id"]) else { return nil }
        if let error = object["error"] as? [String: Any] {
            return .response(id: id, result: nil, error: (error["message"] as? String) ?? "Codex returned an error.")
        }
        return .response(id: id, result: object["result"].map { JSONBox($0) }, error: nil)
    }

    static func request(id: Int, method: String, params: [String: Any]? = nil) -> String {
        var message: [String: Any] = ["id": id, "method": method]
        if let params { message["params"] = params }
        return line(message)
    }

    static func notification(method: String, params: [String: Any]? = nil) -> String {
        var message: [String: Any] = ["method": method]
        if let params { message["params"] = params }
        return line(message)
    }

    static func response(id: RPCID, result: [String: Any]) -> String {
        line(["id": id.json, "result": result])
    }

    static func errorResponse(id: RPCID, code: Int, message: String) -> String {
        line(["id": id.json, "error": ["code": code, "message": message]])
    }

    // MARK: Requests

    /// Codex's switch for its own subagents (`spawn_agent` and the rest).
    static let multiAgentFeature = "features.multi_agent"

    static func initializeParams(version: String = "1") -> [String: Any] {
        [
            "clientInfo": ["name": clientName, "title": "Nook", "version": version],
            // Nook opts out of the per-turn diff stream and reads changes directly from git.
            "capabilities": ["experimentalApi": true, "optOutNotificationMethods": ["turn/diff/updated"]]
        ]
    }

    /// `thread/start` and `thread/resume`: the folder, the model, and the thread config (Nook's MCP bridge when on).
    /// `ownSubagentsOff`: the session is the main thread, so Codex's own subagents are off (`OwnSubagentsOff.codexFeature`).
    /// `skillsOff`: skills the session turned off (`SessionMCP.codexSkills`), in Codex's session-flags layer.
    static func threadParams(cwd: String, model: String, mcpServers: [String: Any]?, resumeID: String?,
                             instructions: String? = nil, ownSubagentsOff: Bool = false, skillsOff: [String] = []) -> [String: Any] {
        var config: [String: Any] = ["tools.update_plan.enabled": true, "mcp_optional_startup_grace_ms": 10_000]
        if let mcpServers { config["mcp_servers"] = mcpServers }
        let skills = SessionMCP.codexSkills(skillsOff)
        if !skills.isEmpty { config["skills"] = ["config": skills] }
        if ownSubagentsOff { config[multiAgentFeature] = false }
        var params: [String: Any] = ["cwd": cwd, "config": config]
        if !model.isEmpty { params["model"] = model }
        // Your session instructions (and the bridge note) as developer instructions, not mixed into the first prompt.
        if let instructions, !instructions.isEmpty { params["developerInstructions"] = instructions }
        if let resumeID {
            params["threadId"] = resumeID
            params["excludeTurns"] = true
        }
        return params
    }

    /// The approval policy, reviewer and sandbox for a turn.
    static func policy(mode: ExecutionMode, permission: PermissionPolicy, cwd: String? = nil,
                       additionalDirectories: [String] = []) -> (approval: String, sandbox: [String: Any]) {
        if mode == .plan { return ("untrusted", ["type": "readOnly"]) }
        switch permission {
        case .ask: return ("untrusted", ["type": "readOnly"])
        // "Auto": the same sandbox as "Allow edits"; what it would ask goes to Codex's reviewer first (`reviewer`).
        case .acceptEdits, .auto:
            var sandbox: [String: Any] = ["type": "workspaceWrite"]
            let extras = additionalDirectories.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !extras.isEmpty {
                var seen: Set<String> = []
                let roots = (([cwd].compactMap { $0 }.filter { !$0.isEmpty }) + extras)
                    .map { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().path }
                    .filter { seen.insert($0).inserted }
                if !roots.isEmpty { sandbox["writableRoots"] = roots }
            }
            return ("on-request", sandbox)
        case .bypass: return ("never", ["type": "dangerFullAccess"])
        }
    }

    /// Who answers Codex's approval requests: Codex's own reviewer subagent for "auto" (it approves routine requests and
    /// sends risky ones on to you), otherwise you. Plan mode always asks you.
    static func reviewer(mode: ExecutionMode, permission: PermissionPolicy) -> String {
        mode != .plan && permission == .auto ? "auto_review" : "user"
    }

    static func turnStartParams(threadID: String, text: String, cwd: String, model: String, mode: ExecutionMode,
                                permission: PermissionPolicy, planModel: String?, effort: String? = nil,
                                additionalDirectories: [String] = []) -> [String: Any] {
        let policy = policy(mode: mode, permission: permission, cwd: cwd, additionalDirectories: additionalDirectories)
        var params: [String: Any] = [
            "threadId": threadID,
            "input": [["type": "text", "text": text]],
            "cwd": cwd,
            // Model catalogues can default summaries to "none"; ask on every turn so the timeline shows the reasoning.
            "summary": "detailed",
            "approvalsReviewer": reviewer(mode: mode, permission: permission),
            "approvalPolicy": policy.approval,
            "sandboxPolicy": policy.sandbox
        ]
        if !model.isEmpty { params["model"] = model }
        params.merge(CodexTurnEffort.param(effort: effort)) { $1 }
        // Codex's own plan mode needs a model name; without one the read-only sandbox and the instruction keep it to a plan.
        if mode == .plan, let planModel, !planModel.isEmpty {
            params["collaborationMode"] = ["mode": "plan", "settings": ["model": planModel, "reasoning_effort": "medium"]]
        }
        return params
    }

    static func steerParams(threadID: String, turnID: String, text: String) -> [String: Any] {
        ["threadId": threadID, "expectedTurnId": turnID, "input": [["type": "text", "text": text]]]
    }

    static func interruptParams(threadID: String, turnID: String) -> [String: Any] {
        ["threadId": threadID, "turnId": turnID]
    }

    /// `thread/sample`: a one-off answer from the thread's context after `turnID`, without changing the thread (the
    /// suggested next prompt). Low effort: it is a line, not work.
    static func sampleParams(threadID: String, turnID: String, prompt: String) -> [String: Any] {
        ["threadId": threadID, "expectedTurnId": turnID, "prompt": prompt, "effort": "low"]
    }

    /// `thread/rollback`: drops the thread's last `numTurns` turns from its history (not the files; Nook restores those).
    /// `thread/goal/set`: a new objective, a new status, or both.
    static func goalParams(threadID: String, objective: String? = nil, status: SessionGoal.Status? = nil) -> [String: Any] {
        var params: [String: Any] = ["threadId": threadID]
        if let objective { params["objective"] = objective }
        if let status { params["status"] = status.rawValue }
        return params
    }

    static func rollbackParams(threadID: String, numTurns: Int) -> [String: Any] {
        ["threadId": threadID, "numTurns": numTurns]
    }

    /// `thread/revert`, newer Codex with paginated history: keeps the history before `beforeTurnID`, that turn and later go.
    static func revertParams(threadID: String, beforeTurnID: String) -> [String: Any] {
        ["threadId": threadID, "beforeTurnId": beforeTurnID]
    }

    /// The answer to an approval request.
    static func decision(_ request: CodexApprovalRequest, allow: Bool, always: Bool) -> [String: Any] {
        switch request.kind {
        case .command, .fileChange:
            return ["decision": allow ? (always ? "acceptForSession" : "accept") : "decline"]
        case .legacyCommand, .legacyPatch:
            return ["decision": allow ? (always ? "approved_for_session" : "approved") : "denied"]
        case .mcpTool:
            guard allow else { return ["action": "decline"] }
            var answer: [String: Any] = ["action": "accept", "content": [String: Any]()]
            if always, request.canRemember { answer["_meta"] = ["persist": "session"] }
            return answer
        }
    }

    /// The answer to `item/tool/requestUserInput`: per question id, the chosen labels or your own text.
    static func answers(_ answers: [String: [String]]) -> [String: Any] {
        ["answers": answers.mapValues { ["answers": $0] }]
    }

    private static func line(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

/// From Codex's notifications and requests to the timeline events Nook already shows for Codex.
enum CodexAppServerMapper {
    static func events(_ message: CodexRPCMessage) -> [CodexStreamEvent] {
        switch message {
        case .response:
            return []
        case .notification(let method, let params):
            return notification(method, params.dictionary)
        case .request(let id, let method, let params):
            return request(id, method, params.dictionary)
        }
    }

    private static func notification(_ method: String, _ params: [String: Any]) -> [CodexStreamEvent] {
        switch method {
        case "thread/started":
            return ((params["thread"] as? [String: Any])?["id"] as? String).map { [.threadStarted($0)] } ?? []
        case "turn/started":
            return ((params["turn"] as? [String: Any])?["id"] as? String).map { [.turnStarted($0)] } ?? []
        case "item/agentMessage/delta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String, !delta.isEmpty else { return [] }
            return [.messageDelta(id: id, text: delta)]
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String, !delta.isEmpty else { return [] }
            return [.reasoningDelta(id: id, text: delta)]
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return [] }
            return [.commandOutput(id: id, delta: delta)]
        case "item/started":
            if let user = params["item"] as? [String: Any], (user["type"] as? String) == "userMessage" {
                return [.userMessage(text: userMessageText(user), thread: params["threadId"] as? String)]
            }
            return item(params["item"] as? [String: Any], finished: false)
        case "item/completed":
            return item(params["item"] as? [String: Any], finished: true)
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"] as? [String: Any] else { return [] }
            return [.tokenUsage(CodexTokenUsage(last: counts(usage["last"]), total: counts(usage["total"]),
                                                contextWindow: ClaudeStreamParser.number(usage["modelContextWindow"]).map { Int($0) }))]
        case "turn/completed":
            let turn = (params["turn"] as? [String: Any]) ?? [:]
            let error = (turn["error"] as? [String: Any])?["message"] as? String
            let limited = UsageLimits.isCodexUsageLimit((turn["error"] as? [String: Any])?["codexErrorInfo"])
            return (limited ? [.usageLimited] : []) + [.turnFinished(status: (turn["status"] as? String) ?? "completed", error: error,
                                  durationSeconds: ClaudeStreamParser.number(turn["durationMs"]).map { $0 / 1000 })]
        case "error":
            let message = ((params["error"] as? [String: Any])?["message"] as? String) ?? "Codex reported an error."
            if (params["willRetry"] as? Bool) == true { return [.notice(message)] }
            let limited = UsageLimits.isCodexUsageLimit((params["error"] as? [String: Any])?["codexErrorInfo"])
            return (limited ? [.usageLimited] : []) + [.failed(message)]
        case "thread/compacted":
            return [.notice("compact")]
        case "turn/plan/updated":
            return RunTasks.codex(params).map { [.tasks($0)] } ?? []
        case "thread/goal/updated":
            return SessionGoals.codex(params["goal"] as? [String: Any]).map { [.goal($0, thread: params["threadId"] as? String)] } ?? []
        case "thread/goal/cleared":
            return [.goal(.cleared, thread: params["threadId"] as? String)]
        case "account/rateLimits/updated":
            return [.rateLimits(JSONBox(params))]
        default:
            return []
        }
    }

    /// The words of a `userMessage` item: its text inputs, joined; nil when it has none (only pictures).
    static func userMessageText(_ item: [String: Any]) -> String? {
        let parts = ((item["content"] as? [[String: Any]]) ?? []).compactMap { input in
            (input["type"] as? String) == "text" ? input["text"] as? String : nil
        }
        let text = parts.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private static func item(_ item: [String: Any]?, finished: Bool) -> [CodexStreamEvent] {
        guard let item, let id = item["id"] as? String, let type = item["type"] as? String else { return [] }
        switch type {
        case "agentMessage":
            if finished, let questions = asyncQuestions(item) { return [.asyncQuestion(id: id, questions: questions)] }
            guard finished, let text = item["text"] as? String, !text.isEmpty else { return [] }
            return [.messageCompleted(id: id, text: text)]
        case "imageGeneration":
            return [generatedImage(id, item, finished: finished)]
        case "imageView":
            // A picture Codex looked at (`view_image`): a read step, with the picture under it (`ViewedImages`).
            guard let path = (item["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return [] }
            return [.toolCall(id: id, name: "view_image", detail: (path as NSString).lastPathComponent, finished: finished,
                              failed: false, input: JSONBox(["path": path]))]
        case "reasoning":
            guard finished else { return [.reasoningStarted(id: id)] }
            let parts = ((item["summary"] as? [String]) ?? []).isEmpty ? ((item["content"] as? [String]) ?? []) : ((item["summary"] as? [String]) ?? [])
            let text = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [.reasoningCompleted(id: id, text: text)]
        case "commandExecution":
            let command = (item["command"] as? String) ?? ""
            guard finished else { return [.commandStarted(id: id, command: command)] }
            let status = (item["status"] as? String) ?? "completed"
            var exit = ClaudeStreamParser.number(item["exitCode"]).map { Int($0) }
            if exit == nil, status == "failed" || status == "declined" { exit = 1 }
            return [.commandFinished(id: id, command: command, output: (item["aggregatedOutput"] as? String) ?? "", exitCode: exit)]
        case "fileChange":
            guard finished, (item["status"] as? String) != "failed", (item["status"] as? String) != "declined" else { return [] }
            let changes = ((item["changes"] as? [[String: Any]]) ?? []).compactMap { change -> CodexFileChange? in
                guard let path = change["path"] as? String else { return nil }
                let kind = ((change["kind"] as? [String: Any])?["type"] as? String) ?? "update"
                return CodexFileChange(path: path, kind: kind)
            }
            return changes.isEmpty ? [] : [.fileChanges(id: id, changes: changes)]
        case "mcpToolCall":
            var name = (item["tool"] as? String) ?? "mcp"
            var detail = (item["server"] as? String) ?? ""
            if detail == BridgeTool.serverName, let tool = BridgeTool.named(name) {
                name = tool.label
                detail = ((item["arguments"] as? [String: Any]).flatMap(BridgeTool.detail)).map { ToolSummary.oneLine($0, 120) } ?? ""
            }
            let done = finished && (item["status"] as? String) != "inProgress"
            var events: [CodexStreamEvent] = [.toolCall(id: id, name: name, detail: detail, finished: done,
                                                        failed: (item["status"] as? String) == "failed",
                                                        input: CodexToolResult.arguments(item), output: done ? CodexToolResult.text(item) : nil)]
            // A finished call with an app: Nook fetches its page (only for a call that completed without error).
            if finished, (item["status"] as? String) == "completed", item["error"] == nil || item["error"] is NSNull,
               let result = item["result"], !(result is NSNull), let uri = McpApp.resourceUri(codexItem: item),
               let server = item["server"] as? String, let tool = item["tool"] as? String {
                events.append(.mcpApp(id: id, server: server, tool: tool, arguments: item["arguments"].flatMap { McpApp.json($0) },
                                      result: McpApp.json(result), resourceUri: uri))
            }
            return events
        case "dynamicToolCall":
            return [.toolCall(id: id, name: (item["tool"] as? String) ?? "tool", detail: "",
                              finished: finished, failed: (item["success"] as? Bool) == false,
                              input: CodexToolResult.arguments(item), output: finished ? CodexToolResult.text(item) : nil)]
        case "webSearch":
            // Its action names the page it opened or looked in, which the step then lists (`WebSources`).
            var input: [String: Any] = [:]
            if let query = item["query"] as? String, !query.isEmpty { input["query"] = query }
            if let action = item["action"] as? [String: Any] { input["action"] = action }
            return [.toolCall(id: id, name: "web_search", detail: (item["query"] as? String) ?? "", finished: finished, failed: false,
                              input: input.isEmpty ? nil : JSONBox(input))]
        case "collabAgentToolCall":
            // Codex's subagents: spawning one, and every report of their state.
            var events: [CodexStreamEvent] = []
            if (item["tool"] as? String) == "spawnAgent" {
                events.append(.subagentSpawned(id: id, prompt: (item["prompt"] as? String) ?? "", model: item["model"] as? String,
                                               threads: (item["receiverThreadIds"] as? [String]) ?? [],
                                               failed: (item["status"] as? String) == "failed"))
            }
            var states: [String: CodexAgentState] = [:]
            for (thread, raw) in (item["agentsStates"] as? [String: Any]) ?? [:] {
                guard let state = raw as? [String: Any], let status = state["status"] as? String else { continue }
                states[thread] = CodexAgentState(status: status, message: state["message"] as? String)
            }
            if !states.isEmpty { events.append(.subagentStates(states)) }
            return events
        case "plan":
            guard finished, let text = item["text"] as? String, !text.isEmpty else { return [] }
            return [.plan(text)]
        case "contextCompaction":
            return finished ? [.notice("compact")] : [.compaction(.started)]
        case "enteredReviewMode", "exitedReviewMode":
            // `review/start`: Codex sends the reviewer's findings again as the turn's `agentMessage` (also "Review was
            // interrupted" when it failed), so these show nothing of their own.
            return []
        default:
            return []
        }
    }

    /// The questions of a message Codex sends without stopping (`delivery: "async"`, each `{title, options?}` with options
    /// as plain labels). nil for an ordinary message. Your own answer is always possible: it goes as a message.
    static func asyncQuestions(_ item: [String: Any]) -> [RunQuestion]? {
        guard (item["delivery"] as? String) == "async", let raw = item["questions"] as? [[String: Any]] else { return nil }
        let questions = raw.enumerated().compactMap { index, entry -> RunQuestion? in
            guard let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
            let options = ((entry["options"] as? [String]) ?? []).filter { !$0.isEmpty }
                .map { RunQuestionOption(label: $0, description: "") }
            return RunQuestion(id: String(index), header: "", question: title, options: options, multiSelect: false, allowsOther: true)
        }
        return questions.isEmpty ? nil : questions
    }

    /// The tool name a picture Codex generated (`imageGeneration`) gets in the timeline: it is one of the tools that hand
    /// you files (`SharedFiles`), so the saved picture shows as one.
    static let imageTool = "image_generation"

    /// A picture Codex generates: running while it is made, then the file it saved (`savedPath`) with the prompt it used
    /// as the caption, or failed with Codex's reason.
    static func generatedImage(_ id: String, _ item: [String: Any], finished: Bool) -> CodexStreamEvent {
        let prompt = ((item["revisedPrompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard finished else { return .toolCall(id: id, name: imageTool, detail: "", finished: false, failed: false) }
        let failure = item["failure"].flatMap { $0 is NSNull ? nil : $0 }
        let reason = (failure as? [String: Any])?["message"] as? String ?? failure as? String
        let path = ((item["savedPath"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = failure != nil || (item["status"] as? String) == "failed"
        var input: [String: Any] = [:]
        if !failed, !path.isEmpty { input["files"] = [path] }
        if !prompt.isEmpty { input["caption"] = prompt }
        return .toolCall(id: id, name: imageTool, detail: ToolSummary.oneLine(prompt, 80), finished: true, failed: failed,
                         input: JSONBox(input), output: failed ? (reason ?? "") : nil)
    }

    private static func request(_ id: RPCID, _ method: String, _ params: [String: Any]) -> [CodexStreamEvent] {
        switch method {
        case "item/commandExecution/requestApproval":
            return [.approval(CodexApprovalRequest(rpcID: id, kind: .command, itemID: (params["itemId"] as? String) ?? id.text,
                                                   command: (params["command"] as? String) ?? "", cwd: (params["cwd"] as? String) ?? "",
                                                   reason: (params["reason"] as? String) ?? ""))]
        case "item/fileChange/requestApproval":
            return [.approval(CodexApprovalRequest(rpcID: id, kind: .fileChange, itemID: (params["itemId"] as? String) ?? id.text,
                                                   command: "", cwd: (params["grantRoot"] as? String) ?? "",
                                                   reason: (params["reason"] as? String) ?? ""))]
        case "execCommandApproval":
            let command = (params["command"] as? [String]).map { ToolSummary.command(["command": $0]) ?? "" } ?? ""
            return [.approval(CodexApprovalRequest(rpcID: id, kind: .legacyCommand, itemID: (params["callId"] as? String) ?? id.text,
                                                   command: command, cwd: (params["cwd"] as? String) ?? "",
                                                   reason: (params["reason"] as? String) ?? ""))]
        case "applyPatchApproval":
            return [.approval(CodexApprovalRequest(rpcID: id, kind: .legacyPatch, itemID: (params["callId"] as? String) ?? id.text,
                                                   command: "", cwd: (params["grantRoot"] as? String) ?? "",
                                                   reason: (params["reason"] as? String) ?? ""))]
        case "mcpServer/elicitation/request":
            return mcpApproval(id, params).map { [.approval($0)] } ?? [.unsupportedRequest(id)]
        case "item/tool/requestUserInput":
            let questions = ((params["questions"] as? [[String: Any]]) ?? []).compactMap { raw -> RunQuestion? in
                guard let qid = raw["id"] as? String, let text = raw["question"] as? String else { return nil }
                // No `preview`: Codex's options carry only a label and a description (docs/INTEGRATIONS.md).
                let options = ((raw["options"] as? [[String: Any]]) ?? []).compactMap { option -> RunQuestionOption? in
                    guard let label = option["label"] as? String else { return nil }
                    return RunQuestionOption(label: label, description: (option["description"] as? String) ?? "")
                }
                return RunQuestion(id: qid, header: (raw["header"] as? String) ?? "", question: text, options: options,
                                   multiSelect: false, allowsOther: (raw["isOther"] as? Bool) ?? options.isEmpty)
            }
            return questions.isEmpty ? [.unsupportedRequest(id)] : [.question(rpcID: id, questions: questions)]
        default:
            return [.unsupportedRequest(id)]
        }
    }

    /// An MCP elicitation Nook can answer with Allow or Deny: Codex asking whether an MCP tool may run, or a server
    /// asking to confirm something without fields to fill in. A form with fields (or a sign-in link) is not one.
    static func mcpApproval(_ id: RPCID, _ params: [String: Any]) -> CodexApprovalRequest? {
        guard let mode = params["mode"] as? String, ["form", "openai/form", "openaiForm"].contains(mode) else { return nil }
        let schema = (params["requestedSchema"] as? [String: Any]) ?? [:]
        guard ((schema["properties"] as? [String: Any]) ?? [:]).isEmpty else { return nil }
        let meta = (params["_meta"] as? [String: Any]) ?? [:]
        let isToolCall = (meta["codex_approval_kind"] as? String) == "mcp_tool_call"
        let server = (params["serverName"] as? String) ?? ""
        let message = (params["message"] as? String) ?? ""
        // The tool by its title, else by the name Codex quotes in its question (`… to run tool "move_file"?`).
        let quoted = message.split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
        let tool = isToolCall ? ((meta["tool_title"] as? String) ?? (meta["tool_name"] as? String) ?? quoted ?? "") : ""
        // Codex offers to remember the answer as one value or a list ("session", "always").
        let persist = (meta["persist"] as? [String]) ?? (meta["persist"] as? String).map { [$0] } ?? []
        return CodexApprovalRequest(rpcID: id, kind: .mcpTool, itemID: id.text, command: "", cwd: "",
                                    reason: String(message.prefix(600)),
                                    server: server, tool: tool, arguments: mcpArguments(meta["tool_params_display"]),
                                    canRemember: persist.contains("session"))
    }

    /// The arguments Codex shows with an MCP tool call: a list of `{name, value}` (or `display_name`), or an object.
    private static func mcpArguments(_ raw: Any?) -> [String: String] {
        func text(_ value: Any?) -> String {
            switch value {
            case let string as String: return string
            case let number as Int: return String(number)
            case let number as Double: return String(number)
            case nil: return ""
            case let other?: return ToolSummary.json(other)
            }
        }
        var arguments: [String: String] = [:]
        if let list = raw as? [[String: Any]] {
            for entry in list {
                guard let name = (entry["display_name"] as? String) ?? (entry["name"] as? String) else { continue }
                arguments[name] = text(entry["value"])
            }
        } else if let object = raw as? [String: Any] {
            for (name, value) in object { arguments[name] = text(value) }
        }
        return arguments
    }

    /// Codex counts cached input inside `inputTokens`; keep them apart like the other agents.
    static func counts(_ raw: Any?) -> TokenCounts {
        TokenUsageSplit.codex((raw as? [String: Any]) ?? [:])
    }
}

/// How long the steps that open a session and start a turn may take before Nook gives up on an agent's server (Codex's
/// app-server, an ACP agent). Without a deadline a server that hangs on `initialize` or on opening its thread leaves the
/// turn "working" until you stop it. The turn itself (`session/prompt`, Codex's events) and sign-in have none: they
/// take as long as the work or you do.
enum RPCDeadline {
    static let initialize: TimeInterval = 30
    /// Opening a conversation: a resume reads the whole of a long one first.
    static let openSession: TimeInterval = 120
    /// Starting a turn (Codex's `turn/start` answers once the turn began, not when it ends).
    static let startTurn: TimeInterval = 60
}

/// One `codex app-server` process: requests with replies, notifications and server requests. Lines are handled on the
/// process's own queue; callers hop to the main actor themselves.
final class CodexAppServerClient: @unchecked Sendable {
    let process: AgentProcess
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: (Result<JSONBox, CodexAppServerError>) -> Void] = [:]

    /// Every notification and server request, already mapped, with the raw message for the rest.
    var onMessage: (@Sendable (CodexRPCMessage, [CodexStreamEvent]) -> Void)?
    /// The process ended: exit code and the last lines of stderr. Open requests have failed by then.
    var onExit: (@Sendable (Int32, String) -> Void)?

    /// Its thread was opened with Codex's own subagents off (a main thread); nil for one Nook took over from a keeper.
    var ownSubagentsOff: Bool?

    /// The thread this session talks in, once started or resumed, and the turn that is running.
    var threadID: String? {
        get { lock.withLock { _threadID } }
        set { lock.withLock { _threadID = newValue } }
    }
    var turnID: String? {
        get { lock.withLock { _turnID } }
        set { lock.withLock { _turnID = newValue } }
    }
    /// The last turn that started on the thread, kept after it ends (`thread/sample` names it).
    var lastTurnID: String? {
        get { lock.withLock { _lastTurnID } }
        set { lock.withLock { _lastTurnID = newValue } }
    }
    private var _threadID: String?
    private var _turnID: String?
    private var _lastTurnID: String?

    /// `transport` and `scheduler` replace the process and the clock in tests (a recorded agent, `ReplayTransport`).
    init(spec: LaunchSpec, transport: ProviderTransport? = nil, scheduler: ProcessScheduler = DispatchProcessScheduler()) {
        process = AgentProcess(spec: spec, transport: transport, scheduler: scheduler)
        self.scheduler = scheduler
        // A keeper's agent has seen ids from an earlier Nook: answers to those must not match new requests.
        if spec.keeper?.offset != nil { nextID = AcpRPC.reattachedFirstID() }
    }

    /// Held while a line is written, with the id it takes: everything reaches Codex in the order Nook sent it.
    private let writeLock = NSLock()
    private let scheduler: ProcessScheduler

    var isRunning: Bool { process.isRunning }

    func start() throws {
        process.onLines = { [weak self] lines in
            for line in lines { self?.handle(line) }
        }
        process.onExit = { [weak self] status, stderr in
            guard let self else { return }
            let waiting = self.lock.withLock { () -> [(Result<JSONBox, CodexAppServerError>) -> Void] in
                let list = Array(self.pending.values)
                self.pending.removeAll()
                return list
            }
            for completion in waiting { completion(.failure(.exited(stderr))) }
            self.onExit?(status, stderr)
            // As `AcpClient` does: nothing comes after the exit, and handlers that capture this client would keep it, its
            // process and what they hold in memory for good. On the process's queue, as `handle` is.
            self.onMessage = nil
            self.onExit = nil
        }
        try process.start()
    }

    /// - Parameter timeout: how long the answer may take (`RPCDeadline`); then the request fails with `.timedOut` and a
    ///   late answer is dropped. Nil waits for as long as the process lives.
    func request(_ method: String, _ params: [String: Any]? = nil, timeout: TimeInterval? = nil,
                 completion: @escaping (Result<JSONBox, CodexAppServerError>) -> Void) {
        let id = writeLock.withLock { () -> Int in
            let id = lock.withLock { () -> Int in
                let id = nextID
                nextID = AcpRPC.nextRequestID(after: id)
                pending[id] = completion
                return id
            }
            process.send(CodexRPC.request(id: id, method: method, params: params))
            return id
        }
        guard let timeout else { return }
        scheduler.schedule(after: timeout) { [weak self] in
            guard let self, let expired = self.lock.withLock({ self.pending.removeValue(forKey: id) }) else { return }
            expired(.failure(.timedOut(method)))
        }
    }

    func notify(_ method: String, _ params: [String: Any]? = nil) {
        writeLock.withLock { process.send(CodexRPC.notification(method: method, params: params)) }
    }

    func respond(_ id: RPCID, _ result: [String: Any]) {
        writeLock.withLock { process.send(CodexRPC.response(id: id, result: result)) }
    }

    func respondError(_ id: RPCID, code: Int = -32601, message: String) {
        writeLock.withLock { process.send(CodexRPC.errorResponse(id: id, code: code, message: message)) }
    }

    func stop() {
        process.closeInput()
        process.stop(grace: 2)
    }

    private func handle(_ line: String) {
        guard let message = CodexRPC.parse(line) else { return }
        if case .response(let id, let result, let error) = message {
            let completion = lock.withLock { pending.removeValue(forKey: id) }
            if let error { completion?(.failure(.server(error))) } else { completion?(.success(result ?? JSONBox([String: Any]()))) }
            return
        }
        onMessage?(message, CodexAppServerMapper.events(message))
    }
}

enum CodexAppServerError: Error, Equatable, LocalizedError {
    case server(String)
    case exited(String)
    /// No answer within the request's deadline (`RPCDeadline`): the agent's server hangs.
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .server(let message): return message
        case .exited(let stderr): return stderr.isEmpty ? "codex app-server stopped." : stderr
        case .timedOut(let method): return tr("ws.rpc.timedOut", method)
        }
    }

    var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }

    /// Codex is too old for this method (or for `app-server` at all): use `codex exec` instead.
    var meansUnsupported: Bool {
        let text = (errorDescription ?? "").lowercased()
        return text.contains("method not found") || text.contains("unknown method") || text.contains("unknown variant")
            || text.contains("unrecognized subcommand") || text.contains("unexpected argument")
    }
}
