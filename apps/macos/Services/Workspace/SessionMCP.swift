import Foundation

// MCP servers and skills chosen per session. The MCP servers you added to Nook (Settings › Connections › MCP) can go to a
// coding agent session too: you pick them in the new-session composer or in a running session's options, and a project
// can set the ones its sessions start with (Settings › Projects). Each agent gets them the way its CLI takes them
// (`ProviderCapabilities.sessionMCP`); skills you turn off for a session are taken away where the agent can, and named in
// its instructions where it cannot (`ProviderCapabilities.skillsOff`). A change on a running session counts from the
// agent's next start or resume. Foundation only, tested in `SessionMCPTests`.

/// What one session takes from Nook's MCP servers and its skills. Stored on the session (`WorkspaceRun.sessionMCP`) and as
/// a project's defaults.
struct SessionMCPSelection: Codable, Equatable, Sendable {
    /// Ids of Nook's MCP servers (`MCPServerConfig.id`) the agent gets, next to its own.
    var servers: [String] = []
    /// Skills (by name) the agent does not use in this session.
    var skillsOff: [String] = []
    /// Only these servers: the agent's own servers stay off, where its CLI can do that (`ExclusiveMCPDelivery`).
    var exclusive: Bool? = nil

    var isEmpty: Bool { servers.isEmpty && skillsOff.isEmpty && exclusive != true }

    /// Sorted, each once, without empty names, so two selections that mean the same compare equal.
    var normalized: SessionMCPSelection {
        func clean(_ list: [String]) -> [String] {
            Array(Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        }
        return SessionMCPSelection(servers: clean(servers), skillsOff: clean(skillsOff), exclusive: exclusive == true ? true : nil)
    }

    /// What a launch depends on: a kept process is reused only with the same (Claude Code's `claudeKey`).
    var launchKey: String {
        let clean = normalized
        guard !clean.isEmpty else { return "" }
        return "mcp:" + clean.servers.joined(separator: ",") + ";skills-off:" + clean.skillsOff.joined(separator: ",")
            + (clean.exclusive == true ? ";exclusive" : "")
    }

    func toggling(server id: String, on: Bool) -> SessionMCPSelection {
        var next = self
        next.servers.removeAll { $0 == id }
        if on { next.servers.append(id) }
        return next.normalized
    }

    func toggling(skill name: String, on: Bool) -> SessionMCPSelection {
        var next = self
        next.skillsOff.removeAll { $0 == name }
        if !on { next.skillsOff.append(name) }
        return next.normalized
    }

    /// nil for an empty selection, so a session that chose nothing stores nothing.
    var stored: SessionMCPSelection? { normalized.isEmpty ? nil : normalized }
}

/// How a session's chosen MCP servers reach its agent (`ProviderCapabilities.sessionMCP`).
enum SessionMCPDelivery: Equatable, Sendable {
    /// A config file of the session's own (0600) as `--mcp-config`: Claude Code.
    case claudeConfigFile
    /// `mcp_servers` in the app-server's thread config; `-c mcp_servers.*` overrides for `codex exec`: Codex.
    case codexConfig
    /// `mcpServers` of ACP's `session/new` and `session/load` (an https server only when the agent's `initialize` offers
    /// `mcpCapabilities.http`), and OpenCode's own server (`PUT /api/experimental/mcp/<name>`): every ACP agent.
    case acpSession
    /// The agent has no MCP: Pi.
    case none
}

/// How skills turned off for a session are kept from its agent (`ProviderCapabilities.skillsOff`).
enum SkillsOffDelivery: Equatable, Sendable {
    /// Claude Code: `skillOverrides` set to "off" in its `--settings` layer, which outranks your own and the project's
    /// settings files, so the skill leaves the model's list and the `/` menu.
    case claudeSettings
    /// Codex: `skills.config` entries with `enabled = false` in the thread config (app-server) or as `-c` (`codex exec`).
    case codexConfig
    /// OpenCode's own server: a `skill` deny rule per name in the session's rules; over ACP it falls back to the note.
    case openCodeRules
    /// The agent has no switch for one skill: the session's instructions ask it to leave them alone.
    case instructionOnly
}

/// How "only these servers" leaves the agent's own servers out (`ProviderCapabilities.exclusiveMCP`).
enum ExclusiveMCPDelivery: Equatable, Sendable {
    /// Claude Code's `--strict-mcp-config`: only the servers of `--mcp-config` (Nook's bridge and the chosen ones).
    case claudeStrict
    /// Gemini CLI's `--allowed-mcp-server-names`: Nook's bridge and the chosen servers by name.
    case geminiAllowList
    /// The agent has no such switch: its own servers stay on.
    case none
}

/// One chosen server, ready for an agent. Secret values (environment variables of a program, headers of an https server)
/// only travel in a session file of its own (0600) or over the agent's protocol on stdin, never on a command line.
struct SessionMCPServer: Equatable, Sendable {
    enum Transport: Equatable, Sendable {
        case stdio(command: String, arguments: [String])
        case http(url: String)
    }

    /// The server's name in the agent: Nook's id, made safe for every agent's config (`SessionMCP.serverName`).
    var name: String
    var transport: Transport
    /// Environment variables (stdio) or headers (http), from the Keychain.
    var secrets: [String: String] = [:]
    /// The server signs in with OAuth: Nook's tokens never go to an agent, which signs in itself (its own `/mcp`).
    var signsIn = false

    var isHTTP: Bool { if case .http = transport { return true } else { return false } }
}

/// What the agent of one launch gets from its session's selection.
struct SessionMCPLaunch: Equatable, Sendable {
    var servers: [SessionMCPServer] = []
    var skillsOff: [String] = []
    var exclusive = false
    /// Claude Code: the session's config file (0600) holding `servers`.
    var claudeConfigFile: String? = nil
    /// `codex exec`: per server name, the file (0600) with its environment, read by `SessionMCP.envWrapper`.
    var envFiles: [String: String] = [:]

    var isEmpty: Bool { servers.isEmpty && skillsOff.isEmpty && !exclusive }
}

enum SessionMCP {
    /// The name the user's server gets in the agent: lower case letters, digits, `-` and `_`. Never `nook`, which is Nook's
    /// own bridge (`BridgeTool.serverName`).
    static func serverName(_ id: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        var name = String(id.lowercased().map { allowed.contains($0) ? $0 : "-" })
        while name.hasPrefix("-") { name.removeFirst() }
        if name.isEmpty { name = "server" }
        return name == "nook" ? "nook-user" : name
    }

    /// A variable name a shell and every agent take: letters, digits and `_`, not starting with a digit.
    static func isVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, !CharacterSet.decimalDigits.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "_" }
    }

    /// The servers of `selection` that exist and are on, in the order of `available`.
    static func chosen<Server>(_ selection: SessionMCPSelection?, available: [Server], id: (Server) -> String,
                               enabled: (Server) -> Bool) -> [Server] {
        let wanted = Set(selection?.servers ?? [])
        return available.filter { wanted.contains(id($0)) && enabled($0) }
    }

    /// Skill names safe to put in a launch argument or a sentence.
    static func cleanSkills(_ names: [String]) -> [String] {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))
        return Array(Set(names.filter { !$0.isEmpty && $0.unicodeScalars.allSatisfy { allowed.contains($0) } })).sorted()
    }

    // MARK: Claude Code

    /// The `--mcp-config` file: the chosen servers in Claude Code's own shape. An OAuth server goes by its address only.
    static func claudeConfig(_ servers: [SessionMCPServer]) -> Data {
        var entries: [String: Any] = [:]
        for server in servers {
            switch server.transport {
            case .stdio(let command, let arguments):
                var entry: [String: Any] = ["type": "stdio", "command": command, "args": arguments]
                let env = server.secrets.filter { isVariableName($0.key) }
                if !env.isEmpty { entry["env"] = env }
                entries[server.name] = entry
            case .http(let url):
                var entry: [String: Any] = ["type": "http", "url": url]
                if !server.signsIn, !server.secrets.isEmpty { entry["headers"] = server.secrets }
                entries[server.name] = entry
            }
        }
        let config: [String: Any] = ["mcpServers": entries]
        return (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// Claude Code's launch arguments for the launch: its config file, `--strict-mcp-config` for "only these", and the
    /// skills it may not use.
    static func claudeArguments(_ launch: SessionMCPLaunch, provider: RunProvider) -> [String] {
        var arguments: [String] = []
        if let file = launch.claudeConfigFile, !launch.servers.isEmpty, provider.capabilities.sessionMCP == .claudeConfigFile {
            arguments += ["--mcp-config", file]
        }
        if launch.exclusive, provider.capabilities.exclusiveMCP == .claudeStrict { arguments.append("--strict-mcp-config") }
        return arguments
    }

    /// Claude Code's `--settings` entries for the skills off in the session (merged with Nook's other settings).
    static func claudeSettings(skillsOff: [String], provider: RunProvider) -> [String: Any] {
        let skills = cleanSkills(skillsOff)
        guard !skills.isEmpty, provider.capabilities.skillsOff == .claudeSettings else { return [:] }
        return ["skillOverrides": Dictionary(uniqueKeysWithValues: skills.map { ($0, "off") })]
    }

    /// Codex's thread config for the skills off in the session (app-server).
    static func codexSkills(_ skillsOff: [String]) -> [[String: Any]] {
        cleanSkills(skillsOff).map { ["name": $0, "enabled": false] }
    }

    /// `codex exec`: the same as a `-c` override (an inline TOML array of tables).
    static func codexExecSkillArguments(_ skillsOff: [String]) -> [String] {
        let skills = cleanSkills(skillsOff)
        guard !skills.isEmpty else { return [] }
        return ["-c", "skills.config=[" + skills.map { "{ name = \(BridgeLaunch.toml($0)), enabled = false }" }
            .joined(separator: ", ") + "]"]
    }

    // MARK: Codex

    /// The app-server's `mcp_servers` entries (sent over stdin, so secrets may go in). An OAuth server goes by its address;
    /// Codex signs in itself (`codex mcp login`).
    static func codexServers(_ servers: [SessionMCPServer]) -> [String: Any] {
        var entries: [String: Any] = [:]
        for server in servers {
            switch server.transport {
            case .stdio(let command, let arguments):
                var entry: [String: Any] = ["command": command, "args": arguments]
                let env = server.secrets.filter { isVariableName($0.key) }
                if !env.isEmpty { entry["env"] = env }
                entries[server.name] = entry
            case .http(let url):
                var entry: [String: Any] = ["url": url]
                if !server.signsIn, !server.secrets.isEmpty { entry["http_headers"] = server.secrets }
                entries[server.name] = entry
            }
        }
        return entries
    }

    /// `codex exec`: the servers as `-c` overrides. Everything here is on the command line, so a program's secrets are
    /// read from its file by `envWrapper`, and an https server with secret headers is left out (`skippedByCodexExec`).
    static func codexExecArguments(_ launch: SessionMCPLaunch) -> [String] {
        var arguments: [String] = []
        for server in launch.servers where !skippedByCodexExec(server, launch: launch) {
            let prefix = "mcp_servers." + server.name
            switch server.transport {
            case .stdio(let command, let args):
                let run = launch.envFiles[server.name].map { envWrapper(command: command, arguments: args, file: $0) }
                    ?? (command: command, arguments: args)
                arguments += ["-c", "\(prefix).command=\(BridgeLaunch.toml(run.command))",
                              "-c", "\(prefix).args=[" + run.arguments.map(BridgeLaunch.toml).joined(separator: ", ") + "]"]
            case .http(let url):
                arguments += ["-c", "\(prefix).url=\(BridgeLaunch.toml(url))"]
            }
        }
        return arguments
    }

    /// Whether `codex exec` must leave a server out: its secrets could only go on the command line.
    static func skippedByCodexExec(_ server: SessionMCPServer, launch: SessionMCPLaunch) -> Bool {
        switch server.transport {
        case .stdio: return !server.secrets.isEmpty && launch.envFiles[server.name] == nil
        case .http: return !server.signsIn && !server.secrets.isEmpty
        }
    }

    /// A program started through `/bin/sh`, which reads its variables from `file` first: the secrets stay off every
    /// command line and out of the agent's own environment (its shell commands never see them).
    static func envWrapper(command: String, arguments: [String], file: String) -> (command: String, arguments: [String]) {
        ("/bin/sh", ["-c", #"set -a; . "$0"; set +a; exec "$@""#, file, command] + arguments)
    }

    /// The file `envWrapper` reads: one `export NAME='value'` per variable, quoted for the shell.
    static func envFile(_ secrets: [String: String]) -> String {
        secrets.filter { isVariableName($0.key) }.sorted { $0.key < $1.key }
            .map { "export \($0.key)='" + $0.value.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
            .joined(separator: "\n") + "\n"
    }

    // MARK: ACP and OpenCode

    /// The `mcpServers` entries of `session/new` (and `session/load`). An https server only when the agent said it takes
    /// one (`mcpCapabilities.http`); every ACP agent takes a program.
    static func acpServers(_ servers: [SessionMCPServer], http: Bool) -> [[String: Any]] {
        servers.compactMap { server in
            func pairs(_ values: [String: String]) -> [[String: String]] {
                values.sorted { $0.key < $1.key }.map { ["name": $0.key, "value": $0.value] }
            }
            switch server.transport {
            case .stdio(let command, let arguments):
                return ["name": server.name, "command": command, "args": arguments,
                        "env": pairs(server.secrets.filter { isVariableName($0.key) })]
            case .http(let url):
                guard http else { return nil }
                return ["type": "http", "name": server.name, "url": url, "headers": pairs(server.signsIn ? [:] : server.secrets)]
            }
        }
    }

    /// OpenCode's own server: one MCP server for the session (`PUT /api/experimental/mcp/<name>`).
    static func openCodeConfig(_ server: SessionMCPServer) -> [String: Any] {
        switch server.transport {
        case .stdio(let command, let arguments):
            return ["config": ["type": "local", "command": [command] + arguments,
                               "environment": server.secrets.filter { isVariableName($0.key) }] as [String: Any]]
        case .http(let url):
            var config: [String: Any] = ["type": "remote", "url": url]
            if !server.signsIn, !server.secrets.isEmpty { config["headers"] = server.secrets }
            return ["config": config]
        }
    }

    /// OpenCode's name for a session's server: one per session, so another session in the same folder never gets it
    /// (`OpenCodeServe.rules` denies every `nook-*` server but the session's own). Short: OpenCode hides tools whose names
    /// pass 64 characters.
    static func openCodeName(_ server: SessionMCPServer, runID: UUID) -> String {
        openCodePrefix(runID: runID) + server.name
    }

    static func openCodePrefix(runID: UUID) -> String {
        "nook-" + runID.uuidString.prefix(8).lowercased() + "-"
    }

    /// The launch arguments of an ACP agent for "only these servers": Gemini CLI's allow list, with Nook's bridge.
    static func exclusiveArguments(_ launch: SessionMCPLaunch?, provider: RunProvider, bridge: Bool) -> [String] {
        guard let launch, launch.exclusive, provider.capabilities.exclusiveMCP == .geminiAllowList else { return [] }
        let names = (bridge ? [BridgeTool.serverName] : []) + launch.servers.map(\.name)
        // An empty allow list would mean "all of them"; a name nobody uses keeps every server off instead.
        return ["--allowed-mcp-server-names", names.isEmpty ? "none" : names.joined(separator: ",")]
    }

    // MARK: Skills

    /// For an agent without a switch per skill: the sentence its instructions get; nil when none is off or the agent
    /// takes them away itself.
    static func skillsNote(_ skillsOff: [String], provider: RunProvider) -> String? {
        let skills = cleanSkills(skillsOff)
        // OpenCode over its own server also gets deny rules; over ACP (an older OpenCode) only this note reaches it.
        guard !skills.isEmpty, [.instructionOnly, .openCodeRules].contains(provider.capabilities.skillsOff) else { return nil }
        return "The user turned these skills off for this session; do not use them: " + skills.joined(separator: ", ") + "."
    }
}

/// The files of a session's chosen servers: Claude Code's config, and the environment files `codex exec` reads. Written
/// like the bridge's token files (`BridgeTokenFiles`: 0600, in a 0700 folder), removed with the session and when Nook starts.
enum SessionMCPFiles {
    static func claudeConfig(_ data: Data, for run: UUID, in directory: URL = NookPaths.sessionMCPDirectory) throws -> String {
        try BridgeTokenFiles.write(String(decoding: data, as: UTF8.self), for: run,
                                   in: directory.appendingPathComponent("claude", isDirectory: true)).path
    }

    static func envFile(_ secrets: [String: String], server: String, for run: UUID,
                        in directory: URL = NookPaths.sessionMCPDirectory) throws -> String {
        try BridgeTokenFiles.write(SessionMCP.envFile(secrets), for: run,
                                   in: directory.appendingPathComponent("env-" + server, isDirectory: true)).path
    }

    /// Every file of one session.
    static func remove(_ run: UUID, in directory: URL = NookPaths.sessionMCPDirectory, fileManager: FileManager = .default) {
        guard let folders = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for folder in folders { BridgeTokenFiles.remove(run, in: folder, fileManager: fileManager) }
    }
}
