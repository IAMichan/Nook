import XCTest

/// Nook's MCP servers and skills per session (`SessionMCP`): how each agent gets them at launch.
final class SessionMCPTests: XCTestCase {
    private let program = SessionMCPServer(name: "github", transport: .stdio(command: "npx", arguments: ["-y", "@x/github"]),
                                           secrets: ["GITHUB_TOKEN": "s3cr'et"])
    private let remote = SessionMCPServer(name: "linear", transport: .http(url: "https://mcp.linear.app/mcp"),
                                          secrets: ["Authorization": "Bearer abc"])
    private let oauth = SessionMCPServer(name: "notion", transport: .http(url: "https://mcp.notion.com/mcp"), signsIn: true)

    private func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: Selection

    func testSelectionIsNormalizedAndKeyed() {
        let selection = SessionMCPSelection(servers: ["b", " a", "b", ""], skillsOff: ["x"], exclusive: false)
        XCTAssertEqual(selection.normalized, SessionMCPSelection(servers: ["a", "b"], skillsOff: ["x"], exclusive: nil))
        XCTAssertEqual(selection.launchKey, "mcp:a,b;skills-off:x")
        XCTAssertEqual(SessionMCPSelection().launchKey, "")
        XCTAssertNil(SessionMCPSelection().stored)
        XCTAssertEqual(SessionMCPSelection().toggling(server: "a", on: true).servers, ["a"])
        XCTAssertEqual(SessionMCPSelection(servers: ["a"]).toggling(server: "a", on: false).servers, [])
        XCTAssertEqual(SessionMCPSelection().toggling(skill: "review", on: false).skillsOff, ["review"])
        XCTAssertEqual(SessionMCPSelection(skillsOff: ["review"]).toggling(skill: "review", on: true).skillsOff, [])
    }

    func testOnlyServersThatExistAndAreOnAreChosen() {
        let available = [("a", true), ("b", false), ("c", true)]
        let chosen = SessionMCP.chosen(SessionMCPSelection(servers: ["a", "b", "z"]), available: available, id: \.0, enabled: \.1)
        XCTAssertEqual(chosen.map(\.0), ["a"])
        XCTAssertTrue(SessionMCP.chosen(nil, available: available, id: \.0, enabled: \.1).isEmpty)
    }

    func testServerNamesAreSafeAndNeverNooksOwn() {
        XCTAssertEqual(SessionMCP.serverName("My Server!"), "my-server-")
        XCTAssertEqual(SessionMCP.serverName("nook"), "nook-user")
        XCTAssertEqual(SessionMCP.serverName("--"), "server")
    }

    func testProjectDefaultsRoundTrip() {
        var overrides = ProjectOverrides()
        let selection = SessionMCPSelection(servers: ["linear", "github"], skillsOff: ["deploy"], exclusive: true)
        for (key, value) in ProjectSettings.storing(selection) {
            if let value { overrides.set(key, value, for: "/p") } else { overrides.reset(key, for: "/p") }
        }
        XCTAssertEqual(ProjectSettings.sessionMCP(overrides: overrides, folder: "/p/sub"), selection.normalized)
        for (key, value) in ProjectSettings.storing(SessionMCPSelection()) {
            XCTAssertNil(value)
            overrides.reset(key, for: "/p")
        }
        XCTAssertEqual(ProjectSettings.sessionMCP(overrides: overrides, folder: "/p"), SessionMCPSelection())
    }

    // MARK: Per agent

    /// Every agent has an answer: the compiler asks for a new one here (the coding agent feature matrix).
    func testEveryAgentSaysHowItTakesServers() {
        for provider in RunProvider.allCases {
            let delivery = provider.capabilities.sessionMCP
            switch provider {
            case .claude: XCTAssertEqual(delivery, .claudeConfigFile)
            case .codex: XCTAssertEqual(delivery, .codexConfig)
            case .pi: XCTAssertEqual(delivery, .none, "Pi has no MCP")
            case .gemini, .antigravity, .opencode, .cursor, .grok, .acp: XCTAssertEqual(delivery, .acpSession)
            }
        }
        XCTAssertEqual(RunProvider.claude.capabilities.skillsOff, .claudeSettings)
        XCTAssertEqual(RunProvider.codex.capabilities.skillsOff, .codexConfig)
        XCTAssertEqual(RunProvider.opencode.capabilities.skillsOff, .openCodeRules)
        XCTAssertEqual(RunProvider.gemini.capabilities.skillsOff, .instructionOnly)
        XCTAssertEqual(RunProvider.claude.capabilities.exclusiveMCP, .claudeStrict)
        XCTAssertEqual(RunProvider.gemini.capabilities.exclusiveMCP, .geminiAllowList)
        XCTAssertEqual(RunProvider.codex.capabilities.exclusiveMCP, .none)
    }

    func testClaudeGetsAConfigFileStrictModeAndSkillRules() {
        let launch = SessionMCPLaunch(servers: [program], skillsOff: ["deploy", "bad name"], exclusive: true,
                                      claudeConfigFile: "/s/claude/run")
        XCTAssertEqual(SessionMCP.claudeArguments(launch, provider: .claude),
                       ["--mcp-config", "/s/claude/run", "--strict-mcp-config"])
        XCTAssertEqual(SessionMCP.claudeArguments(launch, provider: .codex), [], "only Claude Code takes these")
        XCTAssertEqual(SessionMCP.claudeSettings(skillsOff: launch.skillsOff, provider: .claude)["skillOverrides"] as? [String: String],
                       ["deploy": "off"])
        XCTAssertTrue(SessionMCP.claudeSettings(skillsOff: ["deploy"], provider: .codex).isEmpty)
        let config = json(SessionMCP.claudeConfig([program, remote, oauth]))["mcpServers"] as? [String: [String: Any]] ?? [:]
        XCTAssertEqual(config["github"]?["type"] as? String, "stdio")
        XCTAssertEqual(config["github"]?["env"] as? [String: String], ["GITHUB_TOKEN": "s3cr'et"])
        XCTAssertEqual(config["linear"]?["headers"] as? [String: String], ["Authorization": "Bearer abc"])
        XCTAssertNil(config["notion"]?["headers"], "an OAuth server signs in itself")
    }

    func testClaudeLaunchCarriesTheSessionServers() {
        var input = AgentCommand.Input(provider: .claude, executable: "/bin/claude", prompt: "go", model: "", mode: .agent,
                                       permission: .acceptEdits, instructions: "", workingDirectory: "/w",
                                       resumeSessionID: nil, accountEnvironment: [:], runID: UUID())
        input.sessionMCP = SessionMCPLaunch(servers: [program], claudeConfigFile: "/s/c")
        let arguments = AgentCommand.spec(input).arguments
        XCTAssertEqual(arguments.firstIndex(of: "--mcp-config").map { arguments[$0 + 1] }, "/s/c")
        XCTAssertFalse(arguments.joined(separator: " ").contains("s3cr"), "no secret on the command line")
    }

    func testCodexAppServerGetsServersInItsThreadConfig() {
        let servers = SessionMCP.codexServers([program, remote, oauth])
        XCTAssertEqual((servers["github"] as? [String: Any])?["env"] as? [String: String], ["GITHUB_TOKEN": "s3cr'et"])
        XCTAssertEqual((servers["linear"] as? [String: Any])?["http_headers"] as? [String: String], ["Authorization": "Bearer abc"])
        XCTAssertNil((servers["notion"] as? [String: Any])?["http_headers"])
        let params = CodexRPC.threadParams(cwd: "/w", model: "", mcpServers: servers, resumeID: nil)
        XCTAssertNotNil(((params["config"] as? [String: Any])?["mcp_servers"] as? [String: Any])?["github"])
    }

    func testCodexExecKeepsSecretsOffTheCommandLine() {
        var launch = SessionMCPLaunch(servers: [program, remote, oauth])
        XCTAssertTrue(SessionMCP.skippedByCodexExec(program, launch: launch), "no file yet: left out")
        launch.envFiles = ["github": "/s/env-github/run"]
        let arguments = SessionMCP.codexExecArguments(launch)
        let line = arguments.joined(separator: " ")
        XCTAssertFalse(line.contains("s3cr") || line.contains("Bearer"))
        XCTAssertTrue(line.contains(#"mcp_servers.github.command="/bin/sh""#))
        XCTAssertTrue(line.contains("/s/env-github/run"))
        XCTAssertFalse(line.contains("mcp_servers.linear"), "secret headers would be on the command line")
        XCTAssertTrue(line.contains(#"mcp_servers.notion.url="https://mcp.notion.com/mcp""#))
    }

    func testTheEnvironmentFileQuotesForTheShell() {
        XCTAssertEqual(SessionMCP.envFile(["B": "it's", "A": "x", "bad-name": "y"]), "export A='x'\nexport B='it'\\''s'\n")
        let wrapped = SessionMCP.envWrapper(command: "npx", arguments: ["-y", "pkg"], file: "/f")
        XCTAssertEqual(wrapped.command, "/bin/sh")
        XCTAssertEqual(Array(wrapped.arguments.suffix(4)), ["/f", "npx", "-y", "pkg"])
    }

    func testTheEnvironmentWrapperRunsTheProgramWithItsVariables() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = UUID()
        let file = try SessionMCPFiles.envFile(["GREETING": "hi 'there'"], server: "echo", for: run, in: folder)
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let wrapped = SessionMCP.envWrapper(command: "/bin/sh", arguments: ["-c", "printf %s \"$GREETING\""], file: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: wrapped.command)
        process.arguments = wrapped.arguments
        process.environment = [:]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "hi 'there'")
        SessionMCPFiles.remove(run, in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    func testACPAgentsGetServersInSessionNew() {
        let withoutHTTP = SessionMCP.acpServers([program, remote], http: false)
        XCTAssertEqual(withoutHTTP.count, 1)
        XCTAssertEqual(withoutHTTP.first?["env"] as? [[String: String]], [["name": "GITHUB_TOKEN", "value": "s3cr'et"]])
        let withHTTP = SessionMCP.acpServers([program, remote, oauth], http: true)
        XCTAssertEqual(withHTTP[1]["type"] as? String, "http")
        XCTAssertEqual(withHTTP[1]["headers"] as? [[String: String]], [["name": "Authorization", "value": "Bearer abc"]])
        XCTAssertEqual(withHTTP[2]["headers"] as? [[String: String]], [])
        let params = AcpRPC.sessionParams(cwd: "/w", bridge: ("/b", [], [:]), loadID: nil, sessionServers: withoutHTTP)
        XCTAssertEqual((params["mcpServers"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["nook", "github"])
        XCTAssertTrue(AcpSessionCapabilities(initialize: ["agentCapabilities": ["mcpCapabilities": ["http": true]]]).mcpHTTP)
        XCTAssertFalse(AcpSessionCapabilities(initialize: ["agentCapabilities": [:]]).mcpHTTP)
    }

    func testOpenCodeGetsServersOnlyThisSessionMayUse() {
        let id = UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000000")!
        XCTAssertEqual(SessionMCP.openCodeName(program, runID: id), "nook-abcdef12-github")
        let local = SessionMCP.openCodeConfig(program)["config"] as? [String: Any]
        XCTAssertEqual(local?["command"] as? [String], ["npx", "-y", "@x/github"])
        XCTAssertEqual((SessionMCP.openCodeConfig(remote)["config"] as? [String: Any])?["type"] as? String, "remote")
        let rules = OpenCodeServe.rules(permission: .ask, mode: .agent, grants: [], bridgeServer: nil,
                                        sessionServers: SessionMCP.openCodePrefix(runID: id))
        XCTAssertEqual(rules.suffix(2), [OpenCodeServe.Rule(action: "nook-*", resource: "*", effect: "deny"),
                                         OpenCodeServe.Rule(action: "nook-abcdef12-*", resource: "*", effect: "ask")])
        let bypass = OpenCodeServe.rules(permission: .bypass, mode: .agent, grants: [], bridgeServer: nil, sessionServers: "nook-x-")
        XCTAssertEqual(bypass.last?.effect, "allow")
    }

    func testGeminiAllowsOnlyTheChosenServersWithNooksBridge() {
        let launch = SessionMCPLaunch(servers: [program], exclusive: true)
        XCTAssertEqual(SessionMCP.exclusiveArguments(launch, provider: .gemini, bridge: true),
                       ["--allowed-mcp-server-names", "nook,github"])
        XCTAssertEqual(SessionMCP.exclusiveArguments(SessionMCPLaunch(exclusive: true), provider: .gemini, bridge: false),
                       ["--allowed-mcp-server-names", "none"])
        XCTAssertEqual(SessionMCP.exclusiveArguments(launch, provider: .cursor, bridge: true), [])
        XCTAssertEqual(SessionMCP.exclusiveArguments(SessionMCPLaunch(servers: [program]), provider: .gemini, bridge: true), [])
    }

    func testSkillsOffGoInTheInstructionsOfAgentsWithoutASwitch() {
        XCTAssertNil(SessionMCP.skillsNote(["deploy"], provider: .claude), "Claude Code takes them away itself")
        XCTAssertNil(SessionMCP.skillsNote(["deploy"], provider: .codex), "so does Codex")
        XCTAssertEqual(SessionMCP.skillsNote(["deploy", "a b"], provider: .gemini),
                       "The user turned these skills off for this session; do not use them: deploy.")
        XCTAssertNotNil(SessionMCP.skillsNote(["deploy"], provider: .opencode), "for OpenCode over ACP")
        XCTAssertNil(SessionMCP.skillsNote([], provider: .gemini))
    }

    func testCodexAndOpenCodeTurnSkillsOff() {
        let params = CodexRPC.threadParams(cwd: "/w", model: "", mcpServers: nil, resumeID: nil, skillsOff: ["deploy"])
        let skills = ((params["config"] as? [String: Any])?["skills"] as? [String: Any])?["config"] as? [[String: Any]]
        XCTAssertEqual(skills?.first?["name"] as? String, "deploy")
        XCTAssertEqual(skills?.first?["enabled"] as? Bool, false)
        XCTAssertEqual(SessionMCP.codexExecSkillArguments(["deploy"]), ["-c", #"skills.config=[{ name = "deploy", enabled = false }]"#])
        let rules = OpenCodeServe.rules(permission: .bypass, mode: .agent, grants: [], bridgeServer: nil, skillsOff: ["deploy"])
        XCTAssertEqual(rules.last, OpenCodeServe.Rule(action: "skill", resource: "deploy", effect: "deny"))
    }
}
