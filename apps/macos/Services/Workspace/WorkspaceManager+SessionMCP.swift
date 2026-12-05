import Foundation

/// Nook's MCP servers and skills per session (`SessionMCP`): what a launch of the session's agent gets, and changing it on
/// a running session, which counts from the agent's next start or resume.
extension WorkspaceManager {
    /// What this launch of the session's agent gets from its selection; nil when it chose nothing. A session on another
    /// machine gets its skills and "only these" but none of Nook's servers: they run on this Mac, with secrets from its
    /// Keychain. `codexExec`: the secrets of a program go in a file of their own (`SessionMCP.envWrapper`).
    func sessionMCPLaunch(_ run: WorkspaceRun, codexExec: Bool = false) -> SessionMCPLaunch? {
        guard let selection = run.sessionMCP?.normalized, !selection.isEmpty else { return nil }
        var launch = SessionMCPLaunch(skillsOff: selection.skillsOff, exclusive: selection.exclusive == true)
        if !run.isRemote, run.provider.capabilities.sessionMCP != .none {
            let store = MCPServerStore.shared
            let configs = SessionMCP.chosen(selection, available: store.servers, id: \.id, enabled: \.enabled)
            launch.servers = configs.map { config in
                let transport: SessionMCPServer.Transport
                switch config.transport {
                case .stdio(let command, let arguments): transport = .stdio(command: command, arguments: arguments)
                case .http(let url): transport = .http(url: url)
                }
                return SessionMCPServer(name: SessionMCP.serverName(config.id), transport: transport,
                                        secrets: config.signsIn ? [:] : store.secrets(for: config), signsIn: config.signsIn)
            }
        }
        do {
            if run.provider.capabilities.sessionMCP == .claudeConfigFile, !launch.servers.isEmpty {
                launch.claudeConfigFile = try SessionMCPFiles.claudeConfig(SessionMCP.claudeConfig(launch.servers), for: run.id)
            }
            if codexExec {
                for server in launch.servers where !server.secrets.isEmpty {
                    guard case .stdio = server.transport else { continue }
                    launch.envFiles[server.name] = try SessionMCPFiles.envFile(server.secrets, server: server.name, for: run.id)
                }
            }
        } catch {
            // Without its file a server is left out rather than its secrets put on a command line.
            Log.agents.error("Session MCP file: \(error.localizedDescription, privacy: .public)")
            if launch.claudeConfigFile == nil, run.provider.capabilities.sessionMCP == .claudeConfigFile { launch.servers = [] }
        }
        return launch.isEmpty ? nil : launch
    }

    /// Codex's app-server thread: Nook's bridge and the servers chosen for the session.
    func codexThreadServers(_ id: UUID, _ run: WorkspaceRun) -> [String: Any]? {
        var servers = bridge(for: id)?.codexMCPServers(runID: id) ?? [:]
        servers.merge(SessionMCP.codexServers(sessionMCPLaunch(run)?.servers ?? [])) { own, _ in own }
        return servers.isEmpty ? nil : servers
    }

    /// Changes what the session takes. Claude Code waiting between turns starts again with it right away (its kept
    /// process is reused only with the same launch, `claudeKey`); every other agent gets it at its next start or resume,
    /// which the session's options say (and offer: Restart agent).
    func setSessionMCP(_ id: UUID, _ selection: SessionMCPSelection) {
        guard let run = run(id), run.sessionMCP?.normalized ?? SessionMCPSelection() != selection.normalized else { return }
        update(id) { $0.sessionMCP = selection.stored }
        if run.status.isActive { claudeChangedDuringTurn.insert(id) } else { refreshWarmSession(id) }
    }

    /// Whether a change made now waits for the agent's next start: its process (or connection) is open. Claude Code
    /// between turns starts again by itself, so there only a turn at work makes it wait.
    func sessionMCPAppliesLater(_ id: UUID) -> Bool {
        guard let run = run(id) else { return false }
        switch run.provider {
        case .claude: return run.status.isActive
        case .codex: return codexServers[id] != nil
        case .pi: return false
        case .gemini, .opencode, .cursor, .grok, .antigravity, .acp:
            return acpClients[id]?.isRunning == true || openCodeLinks[id]?.sessionID != nil
        }
    }
}
