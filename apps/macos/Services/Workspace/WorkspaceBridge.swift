import Foundation
import AppKit

/// A request from an agent that waits for your decision in the notch: a command that is not clearly harmless, or a
/// pull request.
struct BridgeRequest: Identifiable, Equatable {
    let id: String
    let caller: BridgeCaller
    let tool: BridgeTool
    let title: String
    /// Everything that will happen, never shortened: what you allow is what you saw.
    var detail: String
    let note: String
    let danger: Bool
    let created: Date
    /// The agent's connection; when it goes away (the agent stopped), the request is withdrawn.
    let connection: String
    /// A secret Nook does not keep yet: the request carries a field to type or paste its value in.
    var secretName: String? = nil
    /// Where the user can find or make the secret: a button on the card.
    var signInURL: URL? = nil
    /// Whether the typed value may be kept in Nook's keychain (never for a sudo password).
    var secretKeepable = true
    /// A request for a secret: drawn as its own form (`SecretRequestForm`) instead of `detail`.
    var secret: SecretRequestPreview? = nil
    /// A step in the user's browser: "Always" lets Nook act on this site without asking from now on (the extension's
    /// own per-site switch). nil: the card has no "Always".
    var alwaysSite: String? = nil
    /// A Nook action: the card draws it as a plan step (`ApprovalActionPreview`) instead of `detail`.
    var action: ApprovalActionPreview? = nil
}

/// What a request for a secret shows as its form (`SecretRequestForm`): what it is, why the agent wants it, and where
/// the value goes once given. `BridgeRequest.detail` and `note` still say it in words for the phone.
struct SecretRequestPreview: Equatable {
    /// What the user calls it ("Pages API key"), or the secret's name.
    var title: String
    /// The agent's reason, or for sudo what the password is for.
    var reason: String
    /// A command shown whole under the reason (sudo: what will run as administrator).
    var command: String? = nil
    /// Where the value goes once given: the line at the foot of the form.
    var promise: String
    /// The promise is a warning (the value lands in the agent's conversation).
    var warning = false
    /// Nook already keeps a value under this name: the form has no field, only Allow.
    var stored = false
}

/// A secret's value typed on the request itself, and whether to keep it in Nook's keychain.
struct BridgeSecretAnswer: Equatable {
    let value: String
    let remember: Bool
}

/// The workspace bridge: Nook's terminal, browser and pull requests for coding agents (see WorkspaceBridgeProtocol for
/// the tools and the rules). Agents reach it through `nook-mcp`, which forwards each MCP message over `bridge.sock`.
///
/// Nook is the gatekeeper: reading runs directly; a command runs directly only when it is clearly harmless (or the
/// session has full rights), dangerous commands are refused, and a pull request always waits for you. Everything an
/// agent does here is visible (its terminal and the browser sit next to its session) and lands in the audit log.
@MainActor
final class WorkspaceBridge: ObservableObject {
    static let shared = WorkspaceBridge()

    /// Requests waiting for your decision, oldest first.
    @Published private(set) var pending: [BridgeRequest] = []
    /// Per folder, the tools ("terminal", "browser") an agent used there that you have not looked at yet: a dot on that
    /// tool's icon next to the session.
    @Published private(set) var unseen: [String: Set<String>] = [:]

    weak var app: AppModel?
    var onApproval: ((BridgeRequest) -> Void)?
    var onApprovalGone: ((String) -> Void)?
    /// A waiting request changed (another chat picked for its message): whatever shows it shows the new one.
    var onApprovalChanged: ((BridgeRequest) -> Void)?

    private let server = UnixSocketServer(path: NookPaths.bridgeSocketURL.path)
    /// What ssh forwards sessions on other machines to: everything on it counts as coming from there (`RemoteBridge`).
    private let remoteServer = UnixSocketServer(path: NookPaths.remoteBridgeSocketURL.path)
    private var waiters: [String: CheckedContinuation<Bool, Never>] = [:]
    /// Sites outside this Mac the user let a session open in Nook's browser, by caller: asked once per site per session.
    private var allowedHosts: [String: Set<String>] = [:]
    /// Values typed on a secret request, until the call that asked picks them up.
    private var secretAnswers: [String: BridgeSecretAnswer] = [:]
    /// Requests answered with "Always", until the call that asked picks the answer up.
    private var alwaysAnswers: Set<String> = []
    /// Another chat picked on a waiting message, by the message's preview id (`ApprovalActionPreview.id`).
    private var retargets: [String: ChatRecipientChoice] = [:]
    /// Simulators each session opened with device_open, most recent last.
    private var openDevices: [String: [String]] = [:]
    /// Answers to calls that carried a client_request_id (see WorkspaceBridge+Tools).
    var ledger = BridgeRequestLedger()
    /// The agent that may use the screen now, if any (see WorkspaceBridge+Screen).
    @Published var screenGrant: BridgeScreenGrant?
    /// Gives the screen back when the grant runs out.
    var screenExpiry: Task<Void, Never>?
    private var installed = false
    private var started = false
    /// Removes delivered secrets when the next one runs out (one sleeping task at most; none while there are none).
    private var secretSweep: Task<Void, Never>?
    /// Whether the `sudo -A` helper is in place (`SudoAskpass`).
    private(set) var askpassInstalled = false

    /// How long a request waits for you before the agent hears "not approved".
    private static let approvalTimeout: UInt64 = 600

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        installed = (try? WorkspaceBridgeScript.install()) != nil
        _ = try? NookCommandLine.install()
        askpassInstalled = (try? SudoAskpass.install()) != nil
        // Secrets delivered before the last quit (or crash) never outlive it.
        SecretFiles.standard.removeAll()
        // So do the token files of sessions from that run: their tokens open nothing any more.
        BridgeTokenFiles.removeAll(in: NookPaths.bridgeTokenDirectory)
        // And the MCP server files of sessions (`SessionMCP`): they hold the servers' secrets.
        BridgeTokenFiles.removeAll(in: NookPaths.sessionMCPDirectory)
        server.onMessage = { [weak self] data, connection in
            Task { @MainActor in
                if let self { self.handle(data, connection, remote: false) } else { connection.reply(nil) }
            }
        }
        remoteServer.onMessage = { [weak self] data, connection in
            Task { @MainActor in
                if let self { self.handle(data, connection, remote: true) } else { connection.reply(nil) }
            }
        }
        do {
            try server.start()
            try remoteServer.start()
        } catch {
            Log.agents.error("Workspace bridge socket: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// What a session Nook starts gets on its command line; nil when agent tools are off or the script is missing.
    var launch: BridgeLaunch? {
        guard installed, WorkspaceSettings.shared.agentTools else { return nil }
        return BridgeLaunch(script: NookPaths.bridgeScriptURL.path)
    }

    // MARK: Secret files

    /// Plans the removal of the next delivered secret that runs out. Called after each delivery.
    func scheduleSecretSweep() {
        secretSweep?.cancel()
        secretSweep = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                guard let next = SecretFiles.standard.sweep() else { return }
                let wait = max(1, next.timeIntervalSinceNow)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    /// A session was archived or deleted: its delivered secrets go now.
    func forgetSecrets(run id: UUID) {
        SecretFiles.standard.remove(scope: id.uuidString)
    }

    /// Nook quits: no delivered secret outlives it.
    func removeAllSecrets() {
        secretSweep?.cancel()
        SecretFiles.standard.removeAll()
    }

    // MARK: Decisions

    /// `always`: "Always" on a card that offers it (`BridgeRequest.alwaysSite`).
    func decide(_ id: String, allow: Bool, always: Bool = false) {
        if allow, always, pending.contains(where: { $0.id == id && $0.alwaysSite != nil }) { alwaysAnswers.insert(id) }
        finish(id, allowed: allow)
    }

    /// You picked another chat on a waiting message: the request shows it at once, and Allow sends it there.
    func retarget(_ id: String, to choice: ChatRecipientChoice) {
        guard let index = pending.firstIndex(where: { $0.id == id }), let action = pending[index].action,
              action.message != nil else { return }
        let moved = action.sending(to: choice)
        pending[index].action = moved
        pending[index].detail = moved.text
        retargets[action.id] = choice
        onApprovalChanged?(pending[index])
    }

    /// The chat picked on the request for this message, once (nil: it goes where the agent said).
    func takeRetarget(_ preview: String) -> ChatRecipientChoice? {
        retargets.removeValue(forKey: preview)
    }

    /// The value typed on a waiting secret request, given just before it is allowed; a denied request drops it.
    func give(_ id: String, _ secret: BridgeSecretAnswer) {
        guard waiters[id] != nil, !secret.value.isEmpty else { return }
        secretAnswers[id] = secret
    }

    /// Nobody decided in time: the call is refused, and the action log says so.
    private func expire(_ id: String) {
        guard let request = pending.first(where: { $0.id == id }) else { return }
        let entry = ApprovalAudit.expired(agent: request.caller.agent,
                                                project: (request.caller.directory as NSString).lastPathComponent,
                                                tool: request.tool.rawValue, asked: request.detail)
        app?.store.audit(tool: entry.tool, args: entry.args, result: entry.result)
        finish(id, allowed: false)
    }

    private func finish(_ id: String, allowed: Bool) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        pending.removeAll { $0.id == id }
        onApprovalGone?(id)
        waiter.resume(returning: allowed)
    }

    func ask(_ caller: BridgeCaller, tool: BridgeTool, title: String, detail: String, note: String, danger: Bool,
             connection: String, action: ApprovalActionPreview? = nil) async -> Bool {
        await ask(caller, tool: tool, title: title, detail: detail, note: note, danger: danger, connection: connection,
                  secretName: nil, action: action).allowed
    }

    /// As `ask`, for a secret: with `secretName` the request shows a field, and what was typed there comes back.
    func ask(_ caller: BridgeCaller, tool: BridgeTool, title: String, detail: String, note: String, danger: Bool,
             connection: String, secretName: String?, signInURL: URL? = nil,
             keepable: Bool = true, secret: SecretRequestPreview? = nil,
             action: ApprovalActionPreview? = nil) async -> (allowed: Bool, secret: BridgeSecretAnswer?) {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let request = BridgeRequest(id: id, caller: caller, tool: tool, title: title, detail: detail, note: note,
                                    danger: danger, created: Date(), connection: connection, secretName: secretName,
                                    signInURL: signInURL, secretKeepable: keepable, secret: secret, action: action)
        let allowed = await wait(request)
        return (allowed, secretAnswers.removeValue(forKey: id))
    }

    /// As `ask`, for a step in the user's browser whose card also offers "Always on `site`".
    func ask(_ caller: BridgeCaller, tool: BridgeTool, title: String, detail: String, note: String, connection: String,
             alwaysSite: String, action: ApprovalActionPreview? = nil) async -> (allowed: Bool, always: Bool) {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let request = BridgeRequest(id: id, caller: caller, tool: tool, title: title, detail: detail, note: note,
                                    danger: false, created: Date(), connection: connection, alwaysSite: alwaysSite,
                                    action: action)
        let allowed = await wait(request)
        return (allowed, alwaysAnswers.remove(id) != nil && allowed)
    }

    private func wait(_ request: BridgeRequest) async -> Bool {
        let id = request.id
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            pending.append(request)
            onApproval?(request)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.approvalTimeout * 1_000_000_000)
                self?.expire(id)
            }
        }
    }

    /// The agent hung up (stopped, or its turn ended): its open requests are withdrawn.
    private func connectionClosed(_ connection: String) {
        for request in pending where request.connection == connection { finish(request.id, allowed: false) }
    }

    // MARK: Seen

    /// You looked at `tool` for the session in `directory`: its dot goes away.
    func markSeen(_ directory: String, _ tool: String) {
        let key = WorkspacePathPolicy.normalize(directory)
        guard unseen[key]?.contains(tool) == true else { return }
        unseen[key]?.remove(tool)
        if unseen[key]?.isEmpty == true { unseen[key] = nil }
    }

    func hasUnseen(_ directory: String, _ tool: String) -> Bool {
        guard !directory.isEmpty else { return false }
        return unseen[WorkspacePathPolicy.normalize(directory)]?.contains(tool) == true
    }

    func markUnseen(_ directory: String, _ tool: String) {
        guard !directory.isEmpty else { return }
        unseen[WorkspacePathPolicy.normalize(directory), default: []].insert(tool)
    }

    // MARK: Messages

    struct Context {
        let agentID: String
        let cwd: String
        let env: [String: Any]
        let connection: String
        /// It came through a session on another machine: nothing it says about itself counts without that session's token.
        var remote = false
        /// A cloud assistant (Claude.ai, ChatGPT) that signed in through the relay (`RemoteMCPServer`), and what it may use.
        var assistant: (name: String, level: RemoteAccessLevel)? = nil
    }

    /// One MCP message from an assistant outside this Mac. It has no folder and no session: it gets the tools of its level
    /// only, and everything that is not a read still asks you, as for every agent that is not in Nook.
    func answer(assistant message: [String: Any], name: String, level: RemoteAccessLevel) async -> [String: Any]? {
        let context = Context(agentID: "assistant", cwd: "", env: [:], connection: UUID().uuidString, assistant: (name, level))
        let instructions = "You are an assistant outside Nook; the user's Nook on their Mac answers you. Only the tools listed are available; a tool that changes something asks the user in Nook first and may be refused or take minutes."
        // The relay stops waiting after a few minutes: an approval still open by then is withdrawn, so the call ends as refused.
        let connection = context.connection
        let withdraw = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 270 * 1_000_000_000)
            if !Task.isCancelled { self?.connectionClosed(connection) }
        }
        defer {
            withdraw.cancel()
            connectionClosed(connection)
        }
        // What happened in Nook since the assistant last looked (`NookEventsResource`), at every level: it says no more than
        // session_list does.
        let events = BridgeRPC.Resources(list: [NookEventsResource.descriptor], templates: [NookEventsResource.template]) { uri in
            await MainActor.run { NookEventsResource.text(NookEventCenter.shared.log, address: uri) }
        }
        return await BridgeRPC.response(to: message, instructions: instructions, offered: level.offered, resources: events) { tool, arguments in
            let outcome = await self.call(tool, arguments, context)
            self.audit(tool, BridgeCaller(kind: .external, agent: name, title: "", directory: "", mode: nil, permission: nil),
                       Self.summary(arguments), outcome.isError ? "remote assistant: refused or failed" : "remote assistant: done")
            return outcome
        }
    }

    private func handle(_ data: Data, _ connection: HookConnection, remote: Bool) {
        // `sudo -A` on this Mac asks for the password (SudoAskpass); never over the socket for other machines.
        if !remote, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let request = SudoAskpass.request(in: object) {
            return askpass(request, object, connection)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["message"] as? [String: Any] else {
            connection.reply(nil)
            return
        }
        let context = Context(agentID: (object["agent"] as? String) ?? "agent", cwd: (object["cwd"] as? String) ?? "",
                              env: (object["env"] as? [String: Any]) ?? [:], connection: UUID().uuidString, remote: remote)
        connection.onPeerClosed { [weak self] in
            Task { @MainActor in self?.connectionClosed(context.connection) }
        }
        Task { @MainActor [weak self] in
            guard let self else { connection.reply(nil); return }
            let startedByNook = ((context.env["NOOK_RUN_ID"] as? String) ?? "").isEmpty == false
            let instructions = BridgeLaunch.serverInstructions(startedByNook: startedByNook, remote: remote, agent: context.agentID)
            let response = await BridgeRPC.response(to: message, instructions: instructions) { tool, arguments in
                await self.call(tool, arguments, context)
            }
            guard let response, let reply = try? JSONSerialization.data(withJSONObject: response) else {
                connection.reply(nil)
                return
            }
            connection.reply(reply)
        }
    }

    /// sudo wants a password for an agent's command: a private card with the command and a password field. What you
    /// type goes back to the helper, which hands it to sudo; the agent, the timeline and the action log never see it.
    private func askpass(_ request: SudoAskpass.Request, _ object: [String: Any], _ connection: HookConnection) {
        let context = Context(agentID: SudoAskpass.agentID, cwd: (object["cwd"] as? String) ?? "",
                              env: (object["env"] as? [String: Any]) ?? [:], connection: UUID().uuidString)
        connection.onPeerClosed { [weak self] in
            Task { @MainActor in self?.connectionClosed(context.connection) }
        }
        Task { @MainActor [weak self] in
            guard let self, let caller = self.askpassCaller(context) else {
                connection.reply(SudoAskpass.reply(nil))
                return
            }
            // Secrets switched off for this agent (Settings › Automation › Tools per agent) covers sudo too.
            let agentKey: String? = {
                if case .run(let id) = caller.kind { return self.app?.workspace.run(id)?.provider.rawValue }
                return nil
            }()
            if let agentKey, !WorkspaceSettings.shared.bridgeAccess.allows(.requestSecret, agent: agentKey) {
                self.audit(.requestSecret, caller, "sudo", "geweigerd: tools off for this agent")
                connection.reply(SudoAskpass.reply(nil))
                return
            }
            if case .refuse = self.verdict(.requestSecret, caller) {
                self.audit(.requestSecret, caller, "sudo", "geweigerd")
                connection.reply(SudoAskpass.reply(nil))
                return
            }
            // The card says what the password is for: the command that will run as administrator, or a check that runs
            // nothing. sudo's own prompt ("Password:") adds nothing, so it is left out.
            let purpose = SudoAskpass.purpose(of: request.command)
            let title = purpose.isCheck ? tr("secrets.sudo.checkTitle", caller.agent) : tr("secrets.sudo.title", caller.agent)
            let detail = purpose.isCheck ? (request.command.isEmpty ? "sudo" : request.command) : purpose.command
            let note = purpose.isCheck ? tr("secrets.sudo.checkNote") : tr("secrets.sudo.note")
            let form = SecretRequestPreview(
                title: tr("secrets.sudo.field"),
                reason: tr(purpose.isCheck ? "secrets.form.sudoCheck" : "secrets.form.sudoRun"),
                command: purpose.isCheck ? nil : purpose.command,
                promise: tr("secrets.form.sudoPromise"))
            let (allowed, typed) = await self.ask(caller, tool: .requestSecret, title: title,
                                                  detail: detail, note: note, danger: true,
                                                  connection: context.connection, secretName: "sudo", keepable: false,
                                                  secret: form)
            guard allowed else {
                self.audit(.requestSecret, caller, "sudo", "niet toegestaan")
                connection.reply(SudoAskpass.reply(nil))
                return
            }
            // Allowed where no field was (the phone): the Mac asks for it now.
            let value = typed?.value ?? BridgeSecretPrompt.ask(name: tr("secrets.sudo.field"), agent: caller.agent,
                                                               keepable: false, title: tr("secrets.sudo.promptTitle"),
                                                               detail: purpose.isCheck ? tr("secrets.sudo.promptCheck")
                                                                   : tr("secrets.sudo.promptDetail", purpose.command))?.value
            self.audit(.requestSecret, caller, "sudo", value == nil ? "geannuleerd" : "gegeven")
            connection.reply(SudoAskpass.reply(value))
        }
    }

    /// Who runs sudo: the session Nook started (by its run id and token), or an agent in that folder. The helper never
    /// takes a session's rights; it only decides whose name is on the card.
    private func askpassCaller(_ context: Context) -> BridgeCaller? {
        if let caller = caller(context) { return caller }
        let folder = WorkspacePathPolicy.normalize(context.cwd)
        return BridgeCaller(kind: .external, agent: "sudo", title: "", directory: folder.isEmpty ? NSHomeDirectory() : folder,
                            mode: nil, permission: nil)
    }

    /// The session behind a call: the run Nook started (its id is in the environment), a run working in that folder,
    /// or an agent you started in a terminal that linked the bridge itself.
    private func caller(_ context: Context) -> BridgeCaller? {
        guard let app else { return nil }
        let workspace = app.workspace
        if let assistant = context.assistant {
            return BridgeCaller(kind: .external, agent: assistant.name, title: "", directory: "", mode: nil, permission: nil)
        }
        if context.remote {
            guard let id = BridgeIdentity.run(env: context.env, accepts: workspace.acceptsRemoteBridge),
                  let run = workspace.run(id) else { return nil }
            var caller = caller(run)
            caller.remote = true
            return caller
        }
        // A session Nook runs proves itself with its token; an id without it gets no rights of that session.
        if let id = BridgeIdentity.run(env: context.env, accepts: workspace.acceptsLocalBridge), let run = workspace.run(id) {
            return caller(run)
        }
        let folder = WorkspacePathPolicy.normalize(context.cwd)
        // A script never takes the rights of a session that happens to work in its folder.
        if context.agentID == NookCommandLine.agentID {
            return BridgeCaller(kind: .external, agent: "Command line", title: "", directory: folder, mode: nil, permission: nil)
        }
        guard !folder.isEmpty else { return nil }
        // An agent you started yourself is named after the session it is, but it never takes the rights of a session Nook
        // runs in the same folder: it asks for what is not a read, as every agent outside Nook does.
        let session = app.hub.sessions.first { !$0.cwd.isEmpty && WorkspacePathPolicy.normalize($0.cwd) == folder }
        return BridgeCaller(kind: .external, agent: session?.name ?? Self.displayName(context.agentID),
                            title: session?.summary ?? "", directory: folder, mode: nil, permission: nil)
    }

    private func caller(_ run: WorkspaceRun) -> BridgeCaller {
        BridgeCaller(kind: .run(run.id), agent: run.provider.displayName, title: run.title,
                     directory: run.workingDirectory, mode: run.mode, permission: run.permission)
    }

    private static func displayName(_ agentID: String) -> String {
        switch agentID {
        case "claude-code": return "Claude Code"
        case "codex": return "Codex"
        // The sudo helper is not who asks: an agent in this folder ran sudo.
        case SudoAskpass.agentID: return tr("secrets.sudo.someAgent")
        default: return agentID.isEmpty ? "Agent" : agentID.prefix(1).uppercased() + agentID.dropFirst()
        }
    }

    // MARK: Tools

    private func call(_ tool: BridgeTool, _ arguments: [String: Any], _ context: Context) async -> BridgeRPC.ToolResult {
        guard let caller = self.caller(context) else {
            return .error("Nook could not tell which session this is. Start the agent from a project folder.")
        }
        if let assistant = context.assistant, !assistant.level.allows(tool) {
            audit(tool, caller, Self.summary(arguments), "geweigerd: outside the access level")
            return .error("This sign-in does not include this tool. The user can raise its access level in Nook (Settings › Automation).")
        }
        if caller.remote, !RemoteBridge.allows(tool) { return .error(RemoteBridge.refusal) }
        if caller.remote, tool == .sessionRead, case .run(let own) = caller.kind,
           !RemoteBridge.mayRead(arguments["session_id"] as? String, caller: own) {
            return .error(RemoteBridge.refusal)
        }
        // A group of tools the user switched off for this agent: refused before anything else.
        let agentKey: String
        if case .run(let id) = caller.kind, let run = app?.workspace.run(id) {
            agentKey = run.provider.rawValue
        } else {
            agentKey = BridgeAccess.agentKey(forClient: context.agentID)
        }
        guard WorkspaceSettings.shared.bridgeAccess.allows(tool, agent: agentKey) else {
            audit(tool, caller, Self.summary(arguments), "geweigerd: tools off for this agent")
            return .error(BridgeAccess.refusal(tool, agent: caller.agent))
        }
        // The same browser tool in the user's own browser: it runs as nook_use with the extension's chrome_* tool, so it
        // passes that tool's gates too (access level, remote callers, the Nook apps group, approval for every action).
        if BridgeUserBrowser.wanted(arguments), let use = BridgeUserBrowser.nookUseArguments(for: tool, arguments) {
            // Another machine is refused before it can learn whether a browser is connected here.
            if caller.remote { return .error(RemoteBridge.refusal) }
            let extensionService = BrowserExtensionService.shared
            guard extensionService.enabled, !extensionService.connected.isEmpty else { return .error(BridgeUserBrowser.notConnected) }
            return await call(.nookUse, use, context)
        }
        if !tool.asksInHandler, let refused = await centralGate(tool, arguments, caller, context) { return refused }
        do {
            switch tool {
            case .workspaceInfo: return try await workspaceInfo(caller)
            case .terminalRun: return try await terminalRun(arguments, caller, context)
            case .terminalRead: return try terminalRead(arguments, caller)
            case .terminalList: return terminalList(caller)
            case .terminalStop: return try terminalStop(arguments, caller)
            case .browserOpen: return try await browserOpen(arguments, caller, connection: context.connection)
            case .browserRead: return try await browserRead(caller)
            case .browserScreenshot: return try await browserScreenshot(arguments, caller)
            case .pullRequestCreate: return try await pullRequestCreate(arguments, caller, context)
            case .orchestratorCapabilities, .delegateTask, .taskStatus, .taskWait, .taskCancel:
                return try await delegation(tool, arguments, caller, context)
            case .sessionRead: return sessionRead(arguments)
            case .sessionList: return sessionList(arguments)
            case .sessionSend: return await sessionSend(arguments, caller, context)
            case .sessionStart: return await sessionStart(arguments, caller, context)
            case .sessionWait: return await sessionWait(arguments)
            case .sessionSearch: return await sessionSearch(arguments)
            case .sessionOrganize: return await sessionOrganize(arguments, caller, context)
            case .sessionQuestions: return await sessionQuestions(arguments, caller, context)
            case .renderPage: return renderPage(arguments, caller)
            case .sessionSuggest: return suggestSession(arguments, caller)
            case .workflowRun: return await workflowRun(arguments, caller, context)
            case .deviceList, .deviceOpen, .deviceScreenshot, .deviceClose: return try await device(tool, arguments, caller)
            case .browserSnapshot: return try await browserSnapshot(arguments, caller)
            case .browserClick, .browserType: return try await browserInteract(tool, arguments, caller, context)
            case .browserWaitFor: return await browserWaitFor(arguments, caller)
            case .listScheduledTasks: return listScheduledTasks(arguments, caller)
            case .scheduleTask: return try await scheduleTask(arguments, caller, context)
            case .updateScheduledTask: return await updateScheduledTask(arguments, caller, context)
            case .runScheduledTaskNow: return try await runScheduledTaskNow(arguments, caller, context)
            case .watchPullRequest: return try await watchPullRequest(arguments, caller)
            case .getPullRequestStatus: return try await pullRequestStatus(arguments, caller)
            case .pullRequestCILogs: return try await pullRequestCILogs(arguments, caller)
            case .pullRequestRerunChecks: return try await pullRequestRerunChecks(arguments, caller, context)
            case .pullRequestUpdate: return try await pullRequestUpdate(arguments, caller, context)
            case .requestSecret: return await requestSecret(arguments, caller, context)
            case .nookTools: return nookTools(arguments)
            case .nookUse: return await nookUse(arguments, caller, context)
            case .nookChatList: return nookChatList(arguments)
            case .nookChatRead: return nookChatRead(arguments)
            case .nookChatSend: return await nookChatSend(arguments, caller, context)
            case .chatList, .chatRead, .chatSend: return await chats(tool, arguments, caller, context)
            case .takeOverScreen: return await takeOverScreen(arguments, caller, context)
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }

    /// The policy for a tool whose handler does not ask itself: refused, asked here with the call's arguments, or let
    /// through. Returns the error to send back, or nil when the call may go on.
    private func centralGate(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller,
                             _ context: Context) async -> BridgeRPC.ToolResult? {
        switch verdict(tool, caller) {
        case .allow:
            return nil
        case .refuse(let reason):
            audit(tool, caller, Self.summary(arguments), "geweigerd: \(reason.rawValue)")
            return .error(Self.refusal(reason))
        case .ask(let reason):
            let allowed = await ask(caller, tool: tool, title: tr("bridge.approval.generic", caller.agent, tool.label),
                                    detail: Self.summary(arguments), note: AgentPathFormat.tilde(caller.directory),
                                    danger: false, connection: context.connection)
            guard allowed else {
                audit(tool, caller, Self.summary(arguments), "niet toegestaan")
                return .error(Self.refusal(reason))
            }
            return nil
        }
    }

    /// A call's arguments as one short line for an approval card or the audit log.
    static func summary(_ arguments: [String: Any]) -> String {
        arguments.keys.sorted().map { key in
            let value = arguments[key].map { String(describing: $0) } ?? ""
            return "\(key): \(value.count > 200 ? String(value.prefix(200)) + "…" : value)"
        }.joined(separator: "\n")
    }

    func verdict(_ tool: BridgeTool, _ caller: BridgeCaller, command: CommandAssessment.Level? = nil,
                 localPage: Bool = false, nookAction: Bool = true, answers: Bool = true, ownTask: Bool = false,
                 userAsked: Bool = false) -> BridgeVerdict {
        BridgePolicy.verdict(tool: tool, caller: caller, command: command, enabled: WorkspaceSettings.shared.agentTools,
                             localPage: localPage, nookAction: nookAction, answers: answers, ownTask: ownTask,
                             userAsked: userAsked)
    }

    /// The answer for a refused call, in words the agent can act on.
    static func refusal(_ reason: BridgeVerdict.Reason) -> String {
        switch reason {
        case .disabled: return "The user has switched off agent access to Nook's workspace (Settings › Automation)."
        case .planMode: return "This session is in Plan mode: it may read, not start processes or open pull requests. Describe the step in your plan instead."
        case .dangerous: return "Nook refuses this command through its terminal because it is dangerous. Ask the user to run it themselves if it is really needed."
        case .needsReview, .outward, .delegation, .schedule, .secret, .action, .screen: return "The user did not approve this in Nook."
        }
    }

    func audit(_ tool: BridgeTool, _ caller: BridgeCaller, _ args: String, _ result: String) {
        app?.store.audit(tool: "agent_" + tool.rawValue, args: "\(caller.agent) · \(args)", result: result)
    }

    // MARK: Workspace

    private func workspaceInfo(_ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        var lines = ["# Nook workspace for \(caller.agent)"]
        lines.append("Folder: \(caller.directory)")
        let directory = caller.directory
        let git = await Task.detached(priority: .userInitiated) { () -> (branch: String?, changed: Int?, remote: String?, template: String?) in
            guard let service = GitService.shared else { return (nil, nil, nil, nil) }
            let template = GitService.pullRequestTemplate(service.repositoryRoot(for: directory) ?? directory)
            return (service.currentBranch(directory), service.changedFileCount(directory), service.remoteURL(directory), template)
        }.value
        if let branch = git.branch { lines.append("Branch: \(branch)") }
        if case .run(let id) = caller.kind, let base = app?.workspace.run(id)?.baseBranch, !base.isEmpty {
            lines.append("Base branch: \(base)")
        }
        if let changed = git.changed { lines.append("Uncommitted changes: \(changed) file(s)") }
        if let mode = caller.mode, let permission = caller.permission {
            lines.append("Session: mode \(mode.rawValue), rights \(permission.rawValue)")
        }
        if case .run(let id) = caller.kind, let extras = app?.workspace.run(id)?.attachedProjects, !extras.isEmpty {
            lines.append("")
            lines.append("## Additional projects")
            for path in extras {
                lines.append("- \(WorkspaceManager.projectLabel(for: path)): \(path)")
            }
        }

        lines.append("")
        lines.append("## Terminals in this folder")
        let terminals = TerminalStore.shared.sessions(in: directory)
        if terminals.isEmpty { lines.append("- none") }
        for terminal in terminals { lines.append("- " + describe(terminal, caller)) }

        let servers = await DevServerProbe.pages(
            await Task.detached(priority: .utility) { DevServerScanner.scan(folder: WorkspacePathPolicy.normalize(directory)) }.value)
        lines.append("")
        lines.append("## Local servers in this folder")
        if servers.isEmpty { lines.append("- none listening") }
        for server in servers { lines.append("- \(server.command) (pid \(server.pid)) · \(server.url.absoluteString) — open it with browser_open") }

        lines.append("")
        lines.append("## Browser")
        // Describing the browser must not start it: never opened means nothing open.
        if let browser = SessionBrowsers.shared.existing(for: caller), let url = browser.pageURL {
            lines.append("- \(browser.pageTitle) · \(url.absoluteString)" + (browser.openedBy.map { " (opened by \($0))" } ?? ""))
        } else {
            lines.append("- nothing open")
        }

        lines.append("")
        lines.append("## Pull requests")
        if let remote = git.remote, let repo = GitHubRemote.repository(from: remote) {
            lines.append(GitHubPullRequests.isAvailable
                ? "- \(repo): pull_request_create pushes the branch and opens the pull request with the user's GitHub connection: without asking when the user asked for a pull request, after their approval when you propose it yourself, unless the session has full rights."
                : "- \(repo): no GitHub connection in Nook; pull_request_create pushes the branch and opens GitHub's page in Nook's browser for the user to finish: without asking when the user asked for a pull request, after their approval when you propose it yourself, unless the session has full rights.")
        } else {
            lines.append("- this folder has no GitHub remote")
        }
        if let template = git.template {
            let headings = PullRequestBodyCheck.sections(template).map { "`\($0.heading)`" }
            if !headings.isEmpty {
                lines.append("- The repository has a pull request template; the body of pull_request_create must have its sections, "
                             + "in order and filled in: " + headings.joined(separator: ", ") + ". The call returns what to fix otherwise.")
            }
        }

        lines.append("")
        lines.append("## Rules")
        if !WorkspaceSettings.shared.agentTools {
            lines.append("- The user has switched agent access off: only reading works.")
        } else if caller.mode == .plan {
            lines.append("- Plan mode: you can read terminals and the browser, but not start processes or open pull requests.")
        } else {
            lines.append("- Reading terminals and the browser, opening pages and stopping your own terminals run directly.")
            lines.append(caller.permission == .bypass
                ? "- Commands run directly; dangerous ones are refused."
                : "- Clearly harmless commands run directly; others wait for the user's approval; dangerous ones are refused.")
            lines.append(caller.permission == .bypass
                ? "- A pull request is pushed and opened directly."
                : "- A pull request waits for the user's approval.")
        }
        return BridgeRPC.ToolResult(text: lines.joined(separator: "\n"))
    }

    private func describe(_ terminal: TerminalSession, _ caller: BridgeCaller) -> String {
        var line = "\(terminal.shortID) · \(terminal.title) · "
        if terminal.running {
            line += "running"
        } else {
            line += "exited" + (terminal.exitCode.map { " (\($0))" } ?? "")
        }
        line += " · \(terminal.directory)"
        if let owner = terminal.owner {
            line += owner.key == caller.key ? " · started by you" : " · started by \(owner.agent)"
        } else {
            line += " · the user's own terminal"
        }
        return line
    }

    // MARK: Terminal

    private func terminalRun(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        let command = ((arguments["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .error("Give the command to run.") }
        let folder = try resolveFolder((arguments["cwd"] as? String) ?? "", caller)
        let assessment = CommandRisk.assess(command)
        switch verdict(.terminalRun, caller, command: assessment.level) {
        case .refuse(let reason):
            audit(.terminalRun, caller, command, "geweigerd: \(reason.rawValue)")
            return .error(Self.refusal(reason) + (reason == .dangerous ? " (\(assessment.note))" : ""))
        case .ask:
            let allowed = await ask(caller, tool: .terminalRun, title: tr("bridge.approval.terminal", caller.agent),
                                    detail: command, note: [AgentPathFormat.tilde(folder), assessment.note]
                                        .filter { !$0.isEmpty }.joined(separator: " · "),
                                    danger: false, connection: context.connection)
            guard allowed else {
                audit(.terminalRun, caller, command, "niet toegestaan")
                return .error(Self.refusal(.needsReview))
            }
        case .allow:
            break
        }
        let title = ((arguments["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let terminal = TerminalStore.shared.open(in: folder, command: command,
                                                 title: title.isEmpty ? String(command.prefix(40)) : String(title.prefix(40)),
                                                 owner: TerminalOwner(agent: caller.agent, key: caller.key))
        markUnseen(caller.directory, SessionTool.terminal.rawValue)
        audit(.terminalRun, caller, command, terminal.shortID)
        // Give it a moment, so the agent sees whether it started (or failed) without another call.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let output = terminal.output(lines: 40)
        return BridgeRPC.ToolResult(text: """
        Started in Nook terminal \(terminal.shortID) in \(folder); the user can see it next to your session. \
        Read more output with terminal_read {"terminal_id": "\(terminal.shortID)"} and stop it with terminal_stop.

        Output so far:
        \(output.isEmpty ? "(nothing yet)" : output)
        """)
    }

    /// A folder for a command: absolute, `~/…`, or relative to the caller's folder. It must exist and not be a system folder.
    func resolveFolder(_ raw: String, _ caller: BridgeCaller) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let base = caller.directory.isEmpty ? home : caller.directory
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { path = base }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = URL(fileURLWithPath: base).appendingPathComponent(path).path }
        let normalized = WorkspacePathPolicy.normalize(path)
        switch WorkspacePathPolicy.verdict(for: normalized) {
        case .ok: return normalized
        case .forbidden where normalized == WorkspacePathPolicy.normalize(home): return normalized
        case .forbidden: throw NookError("Nook does not run commands in system folders (\(normalized)).")
        default: throw NookError("That folder does not exist: \(normalized)")
        }
    }

    /// A terminal the caller may see: one in its folder (or below it), or one it started itself.
    private func terminal(_ arguments: [String: Any], _ caller: BridgeCaller) throws -> TerminalSession {
        let reference = (arguments["terminal_id"] as? String) ?? ""
        guard let terminal = TerminalStore.shared.session(reference) else {
            throw NookError("There is no Nook terminal \"\(reference)\". Use terminal_list to see the terminals in your folder.")
        }
        let mine = terminal.owner?.key == caller.key
        let inFolder = TerminalStore.shared.sessions(in: caller.directory).contains { $0 === terminal }
        guard mine || inFolder else { throw NookError("Terminal \(terminal.shortID) belongs to another folder.") }
        return terminal
    }

    private func terminalRead(_ arguments: [String: Any], _ caller: BridgeCaller) throws -> BridgeRPC.ToolResult {
        let terminal = try terminal(arguments, caller)
        let lines = min(400, max(1, (arguments["lines"] as? Int) ?? 80))
        let state = terminal.running ? "running" : "exited" + (terminal.exitCode.map { " with code \($0)" } ?? "")
        let output = terminal.output(lines: lines)
        return BridgeRPC.ToolResult(text: "Terminal \(terminal.shortID) · \(terminal.title) · \(state)\n\n"
                                    + (output.isEmpty ? "(no output)" : output))
    }

    private func terminalList(_ caller: BridgeCaller) -> BridgeRPC.ToolResult {
        let store = TerminalStore.shared
        var list = store.sessions(in: caller.directory)
        for terminal in store.sessions where terminal.owner?.key == caller.key && !list.contains(where: { $0 === terminal }) {
            list.append(terminal)
        }
        guard !list.isEmpty else { return BridgeRPC.ToolResult(text: "No Nook terminals in \(caller.directory).") }
        return BridgeRPC.ToolResult(text: list.map { "- " + describe($0, caller) }.joined(separator: "\n"))
    }

    private func terminalStop(_ arguments: [String: Any], _ caller: BridgeCaller) throws -> BridgeRPC.ToolResult {
        let terminal = try terminal(arguments, caller)
        guard terminal.owner?.key == caller.key else {
            throw NookError("You can only stop terminals you started with terminal_run; \(terminal.shortID) is not one of them.")
        }
        if case .refuse(let reason) = verdict(.terminalStop, caller) { return .error(Self.refusal(reason)) }
        terminal.interrupt()
        let close = (arguments["close"] as? Bool) ?? false
        if close { TerminalStore.shared.close(terminal.id) }
        audit(.terminalStop, caller, terminal.command ?? terminal.title, close ? "gesloten" : "gestopt")
        return BridgeRPC.ToolResult(text: close ? "Stopped and closed terminal \(terminal.shortID)."
                                                : "Sent Ctrl-C to terminal \(terminal.shortID); it stays open with its output.")
    }

    // MARK: Browser

    private func browserOpen(_ arguments: [String: Any], _ caller: BridgeCaller, connection: String) async throws -> BridgeRPC.ToolResult {
        let raw = (arguments["url"] as? String) ?? ""
        guard let url = BridgeURLPolicy.url(raw) else {
            return .error("Nook's browser opens https addresses, and http only on this Mac (localhost, 127.0.0.1). \"\(raw)\" is neither.")
        }
        let host = (url.host ?? "").lowercased()
        // The session's own browser, so a page another session has open stays where it is.
        let browser = SessionBrowsers.shared.ownStore(caller.browserSession)
        guard !browser.agentsStopped else {
            audit(.browserOpen, caller, url.absoluteString, "gestopt door gebruiker")
            return .error(Self.stoppedByUser)
        }
        let local = BridgeURLPolicy.isLoopback(host) || allowedHosts[caller.key]?.contains(host) == true
        switch verdict(.browserOpen, caller, localPage: local) {
        case .refuse(let reason):
            return .error(Self.refusal(reason))
        case .ask(let reason):
            let allowed = await ask(caller, tool: .browserOpen, title: tr("bridge.approval.browserOpen", caller.agent, host),
                                    detail: url.absoluteString, note: tr("bridge.approval.browserOpenNote"), danger: false,
                                    connection: connection)
            guard allowed else {
                audit(.browserOpen, caller, url.absoluteString, "niet toegestaan")
                return .error(Self.refusal(reason))
            }
            allowedHosts[caller.key, default: []].insert(host)
        case .allow:
            break
        }
        // Stopped while the approval waited: the page does not open.
        guard browser.agentDrives(caller.agent) else { return .error(Self.stoppedByUser) }
        // Seen as it opens, in the caller's own chat only: small in its bottom right corner (SessionBrowserCorner).
        SessionBrowsers.shared.showInCorner(browser)
        let failure = await browser.load(url, by: caller.agent)
        // A slow page took part of the glow's time: it runs on from here.
        browser.agentLooks(caller.agent)
        markUnseen(caller.directory, SessionTool.browser.rawValue)
        audit(.browserOpen, caller, url.absoluteString, failure ?? "geladen")
        if let failure { return .error("Opened \(url.absoluteString) in Nook's browser, but it did not load: \(failure)") }
        let title = browser.webView.title ?? ""
        return BridgeRPC.ToolResult(text: "Opened \(browser.webView.url?.absoluteString ?? url.absoluteString) in Nook's browser"
                                    + (title.isEmpty ? "" : " · \(title)")
                                    + ". The user sees it in the corner of your session's chat. Check it with browser_read or browser_screenshot.")
    }

    private func browserRead(_ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        guard let browser = SessionBrowsers.shared.existing(for: caller) else { throw NookError(tr("workbench.browser.nothingOpen")) }
        let page = try await browser.pageText()
        let console = await browser.consoleMessages()
        var text = "# \(page.title)\nURL: \(page.url)\n\n\(page.text.isEmpty ? "(no visible text)" : page.text)"
        text += "\n\n## Console errors and warnings\n" + (console.isEmpty ? "none" : console.suffix(40).joined(separator: "\n"))
        return BridgeRPC.ToolResult(text: text)
    }

    private func browserScreenshot(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        guard let browser = SessionBrowsers.shared.existing(for: caller) else { throw NookError(tr("workbench.browser.nothingOpen")) }
        let image = try await browser.screenshot(maxWidth: (arguments["max_width"] as? Int) ?? 1280)
        let address = browser.webView.url?.absoluteString ?? ""
        return BridgeRPC.ToolResult(text: "Screenshot of \(address)", imageBase64: image.base64EncodedString(),
                                    imageMimeType: "image/jpeg")
    }

    // MARK: Simulator

    /// The device tools: the simulators, one opened in Nook's Simulator page with an agent-device command to drive
    /// it, its screenshot, and closing it.
    private func device(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        if case .refuse(let reason) = verdict(tool, caller) { return .error(Self.refusal(reason)) }
        let requestedID = ((arguments["device_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceKey = caller.directory + "|" + caller.agent
        if AndroidDevices.isAndroid(requestedID) || (requestedID.isEmpty && openDevices[deviceKey]?.last.map(AndroidDevices.isAndroid) == true && tool != .deviceList && tool != .deviceOpen) {
            return await androidDevice(tool, requestedID.isEmpty ? (openDevices[deviceKey]?.last ?? "") : requestedID, arguments, caller, key: deviceKey)
        }
        let hub = DeviceHubService.shared
        defer { hub.stopWhenIdle() }
        await hub.prepare()
        let android = tool == .deviceList ? await Task.detached(priority: .userInitiated) { AndroidDevices.all() }.value : []
        guard hub.state == .ready else {
            guard !android.isEmpty else { return .error(Self.hubProblem(hub.state)) }
            return BridgeRPC.ToolResult(text: McpApp.json(["devices": android.map(Self.androidRow), "open": openDevices[deviceKey] ?? []]) ?? "{}")
        }
        await hub.refreshDevices()
        let key = caller.directory + "|" + caller.agent
        let requested = ((arguments["device_id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        switch tool {
        case .deviceList:
            let devices: [[String: Any]] = android.map(Self.androidRow) + hub.devices.map { ["id": $0.id, "name": $0.name, "version": $0.version, "booted": $0.booted] as [String: Any] }
            let object: [String: Any] = ["devices": devices, "open": openDevices[key] ?? [], "problem": hub.problem ?? ""]
            return BridgeRPC.ToolResult(text: McpApp.json(object) ?? "{}")
        case .deviceOpen:
            let device = requested.isEmpty ? (hub.devices.first { $0.booted } ?? hub.devices.first) : hub.devices.first { $0.id == requested }
            guard let device else { return .error(requested.isEmpty ? "There is no iOS Simulator on this Mac. Create one in Xcode first." : "No simulator with id \(requested). Call device_list.") }
            try await hub.open(device.id)
            let runKey: String = { if case .run(let id) = caller.kind { return id.uuidString } else { return key } }()
            let target = try await hub.agentTarget(runID: runKey, udid: device.id)
            openDevices[key, default: []].removeAll { $0 == device.id }
            openDevices[key, default: []].append(device.id)
            NotificationCenter.default.post(name: .nookOpenSimulator, object: device.id)
            audit(.deviceOpen, caller, device.name, "open")
            let object: [String: Any] = [
                "device": ["id": device.id, "name": device.name, "version": device.version],
                "agentDevice": ["command": target.command, "targetArgs": target.targetArgs],
                "quickStart": DeviceHub.quickStart(device: device.name, version: device.version, command: target.command, targetArgs: target.targetArgs),
            ]
            return BridgeRPC.ToolResult(text: McpApp.json(object) ?? "{}")
        case .deviceScreenshot:
            guard let udid = requested.isEmpty ? openDevices[key]?.last : requested else {
                return .error("No device is open in this session. Call device_open first.")
            }
            let png = try await hub.screenshot(udid)
            let size = DeviceHub.pngSize(png)
            let name = hub.devices.first { $0.id == udid }?.name ?? udid
            return BridgeRPC.ToolResult(text: "Screenshot of \(name)" + (size.map { " (\($0.width)×\($0.height))" } ?? ""),
                                        imageBase64: png.base64EncodedString(), imageMimeType: "image/png")
        case .deviceClose:
            guard let udid = requested.isEmpty ? openDevices[key]?.last : requested else { return BridgeRPC.ToolResult(text: "{}") }
            openDevices[key]?.removeAll { $0 == udid }
            if (arguments["shutdown"] as? Bool) == true { await hub.shutdown(udid) }
            return BridgeRPC.ToolResult(text: "{}")
        default:
            return .error("Unknown device tool.")
        }
    }

    private static func androidRow(_ device: AndroidDevice) -> [String: Any] {
        ["id": device.id, "name": device.name, "platform": "android", "booted": device.running]
    }

    /// An Android device: no device hub, only adb.
    private func androidDevice(_ tool: BridgeTool, _ id: String, _ arguments: [String: Any], _ caller: BridgeCaller,
                               key: String) async -> BridgeRPC.ToolResult {
        let devices = await Task.detached(priority: .userInitiated) { AndroidDevices.all() }.value
        guard let device = devices.first(where: { $0.id == id }) else {
            // It stopped by itself: an open mark must not keep pointing at it.
            openDevices[key]?.removeAll { $0 == id }
            return tool == .deviceClose ? BridgeRPC.ToolResult(text: "{}") : .error("No such Android device. Call device_list.")
        }
        switch tool {
        case .deviceOpen:
            guard let serial = device.serial else {
                do {
                    try AndroidDevices.boot(avd: String(id.dropFirst(AndroidDevices.idPrefix.count + 5)))
                    audit(.deviceOpen, caller, device.name, "boot")
                    return BridgeRPC.ToolResult(text: "Starting \(device.name). Call device_list until it runs under an android: id, then device_open that id.")
                } catch {
                    return .error(error.localizedDescription)
                }
            }
            openDevices[key, default: []].removeAll { $0 == id }
            openDevices[key, default: []].append(id)
            audit(.deviceOpen, caller, device.name, "open")
            return BridgeRPC.ToolResult(text: AndroidDevices.quickStart(serial: serial))
        case .deviceScreenshot:
            guard let serial = device.serial else { return .error("\(device.name) is not running.") }
            guard let png = await Task.detached(priority: .userInitiated, operation: { AndroidDevices.screenshot(serial: serial) }).value else {
                return .error("adb gave no picture of \(device.name).")
            }
            return BridgeRPC.ToolResult(text: "Screenshot of \(device.name)", imageBase64: png.base64EncodedString(), imageMimeType: "image/png")
        case .deviceClose:
            openDevices[key]?.removeAll { $0 == id }
            if (arguments["shutdown"] as? Bool) == true, let serial = device.serial {
                await Task.detached(priority: .userInitiated) { AndroidDevices.shutdown(serial: serial) }.value
            }
            return BridgeRPC.ToolResult(text: "{}")
        default:
            return .error("Unknown device tool.")
        }
    }

    private static func hubProblem(_ state: DeviceHubService.State) -> String {
        switch state {
        case .unavailable(let reason): return reason
        case .needsInstall: return "Nook's simulator tools are not installed yet. Ask the user to install them on the Simulator page in Nook (Agents › Simulator)."
        case .installing, .starting: return "Nook's simulator tools are starting. Try again in a moment."
        case .failed(let message): return "Nook's simulator tools failed: \(message)"
        default: return "Nook's simulator tools are not running."
        }
    }

    // MARK: Pull request

    private func pullRequestCreate(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        let title = ((arguments["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return .error("Give the pull request a title.") }
        // Settings › Agents: no agent credits in a pull request the agent opens, also when it wrote one anyway.
        let written = (arguments["body"] as? String) ?? ""
        let body = AgentCredits.omitsFromCommits ? AgentCredits.strip(written) : written
        let draft = (arguments["draft"] as? Bool) ?? false
        // Asked for in the user's own words ("make a commit and PR"): no second approval. One the agent proposes on its
        // own still asks.
        let userAsked: Bool = {
            guard case .run(let id) = caller.kind, let app else { return false }
            return PullRequestAsked.asked(in: app.workspace.timeline(id), delegated: app.workspace.run(id)?.delegation != nil)
        }()
        let pullRequestVerdict = verdict(.pullRequestCreate, caller, userAsked: userAsked)
        if case .refuse(let reason) = pullRequestVerdict { return .error(Self.refusal(reason)) }
        guard let git = GitService.shared else { throw NookError("Git is not available on this Mac.") }
        let labels = BridgePullRequestUpdate.strings(arguments["labels"])

        // Another worktree of the same repository than the caller's folder, when it asks for one: only one that
        // `git worktree list` of its own repository names.
        var source = caller.directory
        if let requested = BridgeArgs.string(arguments["worktree"]) {
            let own = caller.directory
            let trees = await Task.detached(priority: .userInitiated) { (try? git.worktrees(own)) ?? [] }.value
            switch BridgePullRequestSource.resolve(requested, worktrees: trees, callerDirectory: own) {
            case .failure(let error): return .error(error.message)
            case .success(let tree): if let tree { source = tree.path }
            }
        }
        let directory = source
        let sessionBase: String? = {
            if case .run(let id) = caller.kind { return app?.workspace.run(id)?.baseBranch }
            return nil
        }()
        let requestedBase = ((arguments["base"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let facts = await Task.detached(priority: .userInitiated) {
            () -> (branch: String?, remote: String, url: String?, base: String?, changed: Int?, template: String?) in
            let remotes = git.remotes(directory)
            let remote = remotes.contains("origin") ? "origin" : (remotes.first ?? "origin")
            let base = requestedBase.isEmpty ? (sessionBase ?? git.defaultBaseBranch(directory)) : requestedBase
            let template = GitService.pullRequestTemplate(git.repositoryRoot(for: directory) ?? directory)
            return (git.currentBranch(directory), remote, git.remoteURL(directory, remote: remote), base, git.changedFileCount(directory), template)
        }.value
        // A description that leaves the repository's template goes back to the agent before the user sees it, so a
        // pull request never opens with the template check already failing.
        if let template = facts.template {
            let problems = PullRequestBodyCheck.problems(body: body, template: template)
            if !problems.isEmpty { return .error(PullRequestBodyCheck.refusal(problems, template: template)) }
        }
        guard let branch = facts.branch else { throw NookError("The folder is not on a branch (detached HEAD). Create a branch first.") }
        guard let forge = SourceForge.repository(remoteURL: facts.url) else {
            throw NookError("This folder has no remote Nook recognises (GitHub, GitLab, Bitbucket, Gitea, Forgejo or Azure DevOps), so it cannot open a pull request for it.")
        }
        let repo = forge.displayName
        let word = SourceForge.word(forge)
        var base = facts.base ?? ""
        for prefix in ["origin/", facts.remote + "/"] where base.hasPrefix(prefix) { base = String(base.dropFirst(prefix.count)) }
        guard !base.isEmpty else { throw NookError("Nook could not tell which branch to merge into; pass base.") }
        guard base != branch else { throw NookError("You are on \(branch) itself. Work on a separate branch, then propose the pull request.") }

        // Someone who never connected GitHub in Nook but is signed in to `gh` still gets the pull request through the API.
        await GitHubCLILogin.read()
        let viaConnector = SourceForge.canCreate(forge)
        // Read as prose in the approval: the description is Markdown, the title above it in bold.
        var detail = "\(repo) · `\(branch)` → `\(base)`\(draft && viaConnector ? " · draft" : "")"
        if directory != caller.directory { detail += " · " + AgentPathFormat.tilde(directory) }
        if !labels.isEmpty { detail += " · " + labels.map { "`\($0)`" }.joined(separator: " ") }
        detail += "\n\n**\(title)**"
        let clean = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { detail += "\n\n" + clean }
        var notes = [tr("bridge.approval.prPush", branch, facts.remote)]
        if let changed = facts.changed, changed > 0 { notes.append(tr("bridge.approval.prUncommitted", changed)) }
        if !viaConnector { notes.append(tr("bridge.approval.prBrowser")) }
        let allowed: Bool
        if case .ask = pullRequestVerdict {
            allowed = await ask(caller, tool: .pullRequestCreate, title: tr("bridge.approval.pr", caller.agent), detail: detail,
                                note: notes.joined(separator: " "), danger: false, connection: context.connection)
        } else {
            allowed = true
        }
        guard allowed else {
            audit(.pullRequestCreate, caller, "\(repo) \(branch) → \(base)", "niet toegestaan")
            return .error(Self.refusal(.outward))
        }

        let remote = facts.remote
        do {
            try await Task.detached(priority: .userInitiated) { try git.push(directory, remote: remote, branch: branch) }.value
        } catch {
            audit(.pullRequestCreate, caller, "\(repo) \(branch) → \(base)", "push mislukt")
            throw NookError("Pushing \(branch) to \(remote) failed: \(error.localizedDescription)")
        }
        if case .run(let id) = caller.kind { app?.workspace.refreshGit(id) }

        let runID: UUID? = { if case .run(let id) = caller.kind { return id } else { return nil } }()
        var refused: Error?
        if viaConnector {
            do {
                let link = try await SourceForge.create(repo: forge, title: title, body: body, head: branch, base: base, draft: draft)
                audit(.pullRequestCreate, caller, "\(repo) \(branch) → \(base)", link.absoluteString)
                app?.showCreatedPullRequest(link, run: runID)
                let labelled = await addLabels(labels, to: link, caller)
                return BridgeRPC.ToolResult(text: "Pushed \(branch) to \(remote) and opened the \(word)\(draft ? " as draft" : ""): \(link.absoluteString)\(labelled)")
            } catch {
                // One that already exists for the branch is the answer, not an error.
                if let found = await SourceForge.requests(repo: forge, branch: branch),
                   let open = found.first(where: { $0.state.isOpen }), let link = URL(string: open.url) {
                    audit(.pullRequestCreate, caller, "\(repo) \(branch) → \(base)", link.absoluteString)
                    app?.showCreatedPullRequest(link, run: runID)
                    let labelled = await addLabels(labels, to: link, caller)
                    return BridgeRPC.ToolResult(text: "Pushed \(branch) to \(remote). The branch already has an open \(word): \(link.absoluteString)\(labelled)")
                }
                refused = error
            }
        }
        // No connection, or the forge refused (a rate limit): its own page, in Nook's browser beside the chat rather than
        // a tab in another browser. Nook finds the request made there by its branch and shows it above the composer.
        guard let page = SourceForge.newRequestPage(repo: forge, base: base, head: branch, title: title, body: body, draft: draft) else {
            throw refused ?? NookError("Nook could not make the page for a new \(word) on \(forge.hostName).")
        }
        app?.workspace.openRequestPage(page, run: runID, directory: directory, branch: branch)
        markUnseen(directory, SessionTool.browser.rawValue)
        audit(.pullRequestCreate, caller, "\(repo) \(branch) → \(base)", "pagina op \(forge.hostName) geopend")
        let reason = refused.map { "\(forge.hostName) refused to open it through the API (\($0.localizedDescription)), so " }
            ?? "Nook has no connection to \(forge.hostName), so "
        let unlabelled = labels.isEmpty ? "" : " The labels are not set: once it exists, add them with pull_request_update."
        return BridgeRPC.ToolResult(text: "Pushed \(branch) to \(remote). \(reason)it opened the page for a new \(word) in Nook's browser, in the corner of your chat, for the user to finish. Do not open it in another browser or retry with gh: Nook shows the \(word) above the composer as soon as it exists.\(unlabelled)")
    }

    // MARK: Delegation

    /// Waiting for a result never takes longer than this, whatever the agent asks: nook-mcp and Codex give a call 900 s.
    static let maxWait = 840
    static let defaultWait = 45

    private func delegation(_ tool: BridgeTool, _ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        guard let app, case .run(let parentID) = caller.kind, let parent = app.workspace.run(parentID) else {
            return .error(DelegationPolicy.Denial.notARun.message)
        }
        let workspace = app.workspace
        switch tool {
        case .orchestratorCapabilities:
            return capabilities(parent, workspace)
        case .delegateTask:
            return try await delegateTask(arguments, parent, caller, context, app)
        case .taskStatus:
            guard let task = workspace.delegatedTask((arguments["task_id"] as? String) ?? "", of: parentID) else {
                return .error("No such task. Use the task id that delegate_task returned.")
            }
            return BridgeRPC.ToolResult(text: DelegatedTask.render(workspace.snapshot(of: task)))
        case .taskWait:
            let ids = ((arguments["task_ids"] as? [Any]) ?? []).compactMap { $0 as? String }
            guard !ids.isEmpty, ids.count <= 8 else { return .error("Pass between 1 and 8 task ids from delegate_task.") }
            let tasks = ids.compactMap { workspace.delegatedTask($0, of: parentID) }
            guard tasks.count == ids.count else { return .error("No such task among these ids. Use the task ids that delegate_task returned.") }
            let mode = DelegatedTask.WaitMode(rawValue: (arguments["mode"] as? String) ?? "") ?? .any
            let requested = (arguments["timeout_seconds"] as? Int) ?? Self.defaultWait
            let deadline = Date().addingTimeInterval(TimeInterval(min(max(requested, 1), Self.maxWait)))
            while true {
                let snapshots = tasks.map { workspace.run($0.id).map(workspace.snapshot(of:)) ?? workspace.snapshot(of: $0) }
                if DelegatedTask.waitIsOver(snapshots, mode: mode) {
                    return BridgeRPC.ToolResult(text: DelegatedTask.renderWait(snapshots, waitTimedOut: false))
                }
                if Date() >= deadline || Task.isCancelled {
                    // The tasks go on; each tells the parent when it finishes.
                    for task in tasks where !DelegatedTask.isSettled(workspace.snapshot(of: workspace.run(task.id) ?? task)) {
                        workspace.wakeParent(when: task.id)
                    }
                    return BridgeRPC.ToolResult(text: DelegatedTask.renderWait(snapshots, waitTimedOut: true))
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        case .taskCancel:
            if case .refuse(let reason) = verdict(.taskCancel, caller) { return .error(Self.refusal(reason)) }
            guard let task = workspace.delegatedTask((arguments["task_id"] as? String) ?? "", of: parentID) else {
                return .error("No such task. Use the task id that delegate_task returned.")
            }
            // A task that finished a turn with a message still waiting to go out to it is not done yet.
            let before = workspace.snapshot(of: task).state
            if before.isTerminal {
                return BridgeRPC.ToolResult(text: DelegatedTask.render(workspace.snapshot(of: task)))
            }
            workspace.cancelDelegated(task.id)
            audit(.taskCancel, caller, task.title, "gestopt")
            var snapshot = workspace.snapshot(of: task)
            snapshot.state = .cancelled
            return BridgeRPC.ToolResult(text: DelegatedTask.render(snapshot))
        default:
            return .error("Not a delegation tool.")
        }
    }

    private func capabilities(_ parent: WorkspaceRun, _ workspace: WorkspaceManager) -> BridgeRPC.ToolResult {
        var lines = ["# Agents Nook can run for you"]
        lines.append("You: \(parent.provider.displayName), mode \(parent.mode.rawValue), rights \(parent.permission.rawValue)\(parent.model.isEmpty ? "" : ", model \(parent.model)")")
        let depth = parent.delegation?.depth ?? 0
        lines.append("Delegation depth: \(depth) of \(DelegationPolicy.maxDepth) · running tasks: \(workspace.activeChildren(of: parent.id).count) of \(DelegationPolicy.maxActiveChildren)")
        lines.append("")
        for provider in RunProvider.allCases {
            let installed = workspace.executable(provider) != nil
            var line = "- \(provider.rawValue) (\(provider.displayName)): " + (installed ? "available" : "not installed")
            // The models it runs now: older ones and ones waiting on an agent update stay out.
            let models = workspace.modelChoices(for: provider).filter { !$0.isLegacy && !$0.needsUpdate }.map(\.id)
            if !models.isEmpty { line += " · models: " + models.joined(separator: ", ") }
            line += " · rights: " + provider.capabilities.policies.map(\.rawValue).joined(separator: ", ")
            // The accounts session_start can name: id (label), the connected ones marked, the default first.
            if installed, let app {
                let connected = Set(app.connectedProfiles(for: provider).map(\.id))
                let first = app.connectedProfiles(for: provider).first?.id
                let accounts = app.profiles.profiles(for: provider.kind).sorted { $0.id == first && $1.id != first }.map { profile in
                    "\(profile.id) (\(AccountLabel.name(profile, app: app))\(profile.id == first ? ", default" : "")"
                        + (connected.contains(profile.id) ? "" : ", not logged in") + ")"
                }
                if accounts.count > 1 { line += " · accounts: " + accounts.joined(separator: ", ") }
            }
            lines.append(line)
        }
        lines.append("")
        lines.append("A task or started session never has more rights than you. research, review and design tasks run in Plan mode.")
        return BridgeRPC.ToolResult(text: lines.joined(separator: "\n"))
    }

    private func delegateTask(_ arguments: [String: Any], _ parent: WorkspaceRun, _ caller: BridgeCaller, _ context: Context,
                              _ app: AppModel) async throws -> BridgeRPC.ToolResult {
        let workspace = app.workspace
        let task = ((arguments["task"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return .error("Give the complete brief for the task.") }
        let wait = (arguments["wait"] as? Bool) ?? false
        let timeout = min(Self.maxWait, max(1, (arguments["timeout_seconds"] as? Int) ?? Self.defaultWait))
        let key = ((arguments["client_request_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A typed result: the child ends with JSON matching the schema, which Nook checks (and asks once more for).
        let contract: OutputContract?
        switch OutputSchema.parse(arguments["output_schema"]) {
        case .failure(let failure): return .error(failure.message)
        case .success(let schema): contract = schema.map { OutputContract(schema: OutputSchema.text($0)) }
        }

        // A retry of the same call returns the task that is already there.
        if !key.isEmpty, let existing = workspace.delegatedChild(of: parent.id, key: key) {
            return await finish(existing.id, wait: wait, timeout: timeout, workspace)
        }
        if case .refuse(let reason) = verdict(.delegateTask, caller) { return .error(Self.refusal(reason)) }

        let providerName = ((arguments["agent"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let provider = providerName.isEmpty ? parent.provider
            : RunProvider.allCases.first { $0.rawValue == providerName || $0.displayName.lowercased() == providerName }
        guard let provider else {
            return .error("Unknown agent \"\(providerName)\". Call orchestrator_capabilities for the list.")
        }
        guard workspace.executable(provider) != nil else { return .error("\(provider.displayName) is not installed on this Mac.") }

        let role = DelegationRole(rawValue: ((arguments["role"] as? String) ?? "general").lowercased()) ?? .general
        var requestedMode: ExecutionMode?
        if let plan = arguments["plan"] as? Bool { requestedMode = plan ? .plan : .agent }
        var requestedPermission: PermissionPolicy?
        if let raw = arguments["rights"] as? String {
            guard let policy = PermissionPolicy(rawValue: raw) else { return .error("rights must be ask, acceptEdits or bypass.") }
            requestedPermission = policy
        }
        let rights: DelegationPolicy.Rights
        switch DelegationPolicy.resolve(parentMode: parent.mode, parentPermission: parent.permission, mode: requestedMode,
                                        permission: requestedPermission, role: role, offered: provider.capabilities.policies) {
        case .failure(let denial): return .error(denial.message)
        case .success(let value): rights = value
        }
        let depth = parent.delegation?.depth ?? 0
        if let denial = DelegationPolicy.admit(parentDepth: depth, activeChildren: workspace.activeChildren(of: parent.id).count) {
            return .error(denial.message)
        }

        // What you are asked to approve is everything the other agent will be told and allowed.
        if case .ask = verdict(.delegateTask, caller) {
            var detail = "\(provider.displayName) · \(rights.mode == .plan ? "plan" : "agent") · \(rights.permission.rawValue)\n\n\(task)"
            if role != .general { detail += "\n\n" + role.instruction }
            let allowed = await ask(caller, tool: .delegateTask, title: tr("bridge.approval.delegate", caller.agent), detail: detail,
                                    note: tr("bridge.approval.delegateNote"), danger: false, connection: context.connection)
            guard allowed else {
                audit(.delegateTask, caller, task, "niet toegestaan")
                return .error(Self.refusal(.delegation))
            }
        }

        var config = NewRunConfig()
        config.title = ((arguments["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        config.task = DelegationPolicy.prompt(task: task, role: role)
        if let contract {
            config.outputContract = contract
            config.task += "\n\n" + OutputSchema.instruction(contract.schema)
        }
        config.provider = provider
        config.profileID = provider == parent.provider ? parent.profileID
            : (app.connectedProfiles(for: provider).first ?? app.profiles.preferredProfile(provider.kind)).id
        let model = ((arguments["model"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        config.model = model.isEmpty ? (provider == parent.provider ? parent.model : "") : model
        config.mode = rights.mode
        config.permission = rights.permission
        // Two tasks changing the same files at once overwrite each other: a second writer gets a worktree of its own.
        let writingSiblings = workspace.activeChildren(of: parent.id).filter {
            $0.mode == .agent && $0.isolation == .folder
                && WorkspacePathPolicy.normalize($0.workingDirectory) == WorkspacePathPolicy.normalize(parent.workingDirectory)
        }.count
        let inRepository = !(parent.repoRoot ?? "").isEmpty
        switch DelegationPolicy.placement(requested: arguments["isolation"] as? String, mode: rights.mode,
                                          writingSiblingsInFolder: writingSiblings, inRepository: inRepository) {
        case .failure(let denial):
            return .error(denial.message)
        case .success(.shared):
            config.isolation = .folder
            config.projectPath = parent.workingDirectory
        case .success(.worktree):
            config.isolation = .worktree
            config.projectPath = parent.repoRoot ?? parent.workingDirectory
            // From the parent's branch, so the task starts from what the parent committed.
            config.baseBranch = parent.branch ?? ""
        }
        config.delegation = DelegationLink(parentID: parent.id, key: key.isEmpty ? UUID().uuidString : key, depth: depth + 1,
                                           role: role, wake: !wait)
        let childID: UUID
        do {
            // A shared task works in the same folder as its parent; a worktree task in its own.
            childID = try await workspace.start(config, allowSharedFolder: config.isolation == .folder)
        } catch {
            audit(.delegateTask, caller, task, "mislukt: \(error.localizedDescription)")
            return .error("Nook could not start the task: \(error.localizedDescription)")
        }
        audit(.delegateTask, caller, "\(provider.displayName) · \(task)", childID.uuidString.lowercased())
        return await finish(childID, wait: wait, timeout: timeout, workspace)
    }

    /// The answer for a task: its state now, or after waiting for it. A wait that runs out leaves the task running and
    /// makes sure the parent is told when it finishes.
    private func finish(_ id: UUID, wait: Bool, timeout: Int, _ workspace: WorkspaceManager) async -> BridgeRPC.ToolResult {
        guard wait else {
            guard let run = workspace.run(id) else { return .error("The task is gone.") }
            return BridgeRPC.ToolResult(text: DelegatedTask.render(workspace.snapshot(of: run)))
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while true {
            guard let run = workspace.run(id) else { return .error("The task is gone.") }
            let snapshot = workspace.snapshot(of: run)
            // A question ends the wait too: only you or the parent can answer it.
            if snapshot.state.isTerminal || snapshot.hasPendingQuestion {
                return BridgeRPC.ToolResult(text: DelegatedTask.render(snapshot))
            }
            if Date() >= deadline {
                workspace.wakeParent(when: id)
                return BridgeRPC.ToolResult(text: DelegatedTask.render(snapshot, waitTimedOut: true))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: Session reference

    /// A summary of another session of Nook, for an `@`-mention. The same deterministic summary a handoff uses: what was
    /// asked, answered, run and changed, bounded, never the raw conversation.
    private func sessionRead(_ arguments: [String: Any]) -> BridgeRPC.ToolResult {
        guard let workspace = app?.workspace,
              let id = UUID(uuidString: ((arguments["session_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
              let summary = workspace.sessionSummary(id, beforeEvent: arguments["before_event"] as? Int) else {
            return .error("No such session. Use the id from the reference the user gave you.")
        }
        if (arguments["status_only"] as? Bool) == true, let run = workspace.run(id) {
            // A message still in line is work to come: a script waiting for it must not see the turn before it as the end.
            if !(workspace.queued[id]?.isEmpty ?? true) { return BridgeRPC.ToolResult(text: DelegatedTask.State.running.rawValue) }
            return BridgeRPC.ToolResult(text: workspace.snapshot(of: run).state.rawValue)
        }
        return BridgeRPC.ToolResult(text: summary)
    }

    // MARK: Other sessions

    private func sessionList(_ arguments: [String: Any]) -> BridgeRPC.ToolResult {
        guard let workspace = app?.workspace else { return .error("Nook is not ready.") }
        let lines = workspace.sessionLines(limit: min(50, max(1, (arguments["limit"] as? Int) ?? 15)))
        return BridgeRPC.ToolResult(text: lines.isEmpty ? "No sessions." : lines.joined(separator: "\n"))
    }

    private func sessionSend(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        var senderID: UUID?
        if case .run(let id) = caller.kind { senderID = id }
        let message = ((arguments["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .error("Give the message to send.") }
        guard let id = UUID(uuidString: ((arguments["session_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
              let target = app.workspace.run(id) else {
            return .error("No such session. Use an id from session_list.")
        }
        guard id != senderID else { return .error("You cannot send a message to your own session.") }
        let mode: BridgeSessionArguments.SendMode
        switch BridgeSessionArguments.sendMode(arguments["mode"]) {
        case .success(let value): mode = value
        case .failure(let error): return .error(error.message)
        }
        if mode == .steer, target.status.isActive, !app.workspace.canSteer(id) {
            return .error("\(target.provider.displayName) cannot take a message during its turn here. Use mode queue, auto or restart.")
        }
        if case .refuse(let reason) = verdict(.sessionSend, caller) { return .error(Self.refusal(reason)) }
        do {
            return try await once(.sessionSend, arguments, caller) {
                if case .ask = verdict(.sessionSend, caller) {
                    let allowed = await ask(caller, tool: .sessionSend, title: tr("bridge.approval.message", caller.agent, target.title),
                                            detail: message, note: tr("bridge.approval.messageNote"), danger: false, connection: context.connection)
                    guard allowed else {
                        audit(.sessionSend, caller, target.title, "niet toegestaan")
                        return .error(Self.refusal(.delegation))
                    }
                }
                // The receiver is told this is another agent's message, never the user's own words.
                let origin = caller.title.isEmpty ? caller.agent : "\(caller.agent) in the session \"\(caller.title)\""
                let framed = BridgeSessionArguments.framedAgentMessage(message, from: origin)
                // Whether the task's parent hears of the turn this starts, and whether it carries on the receiver's own work.
                let messageOrigin = DelegatedTask.origin(sender: senderID, senderParent: senderID.flatMap { app.workspace.run($0)?.delegation?.parentID },
                                                  target: id, targetParent: target.delegation?.parentID)
                guard let delivery = app.workspace.deliver(id, text: framed, mode: mode, origin: messageOrigin) else {
                    audit(.sessionSend, caller, target.title, "niet verstuurd")
                    return .error("The session's turn could not take the message. Send it again with mode queue.")
                }
                audit(.sessionSend, caller, target.title, delivery.rawValue)
                switch delivery {
                case .sent: return BridgeRPC.ToolResult(text: "Sent.")
                case .queued: return BridgeRPC.ToolResult(text: "Queued: the session is busy and receives it after its current turn.")
                case .steered: return BridgeRPC.ToolResult(text: "Steered: the running turn takes it now.")
                case .restarted: return BridgeRPC.ToolResult(text: "Restarted: the running turn stops and starts again with your message.")
                }
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }
}
