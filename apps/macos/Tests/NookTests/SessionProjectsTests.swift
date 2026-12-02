import XCTest

final class SessionProjectsTests: XCTestCase {
    typealias P = SessionProjects

    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("session-projects-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func repo(_ name: String) throws -> String {
        let url = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("src"), withIntermediateDirectories: true)
        return url.path
    }

    /// A linked worktree of `repo`: its `.git` is a file pointing into the repository's `.git/worktrees`.
    private func worktree(of repo: String, _ name: String) throws -> String {
        let url = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "gitdir: \(repo)/.git/worktrees/\(name)\n".write(to: url.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        return url.path
    }

    func testFileInAnotherRepositoryAddsThatProject() throws {
        let nook = try repo("nook")
        let mono = try repo("monorepo")
        let added = P.adding(file: mono + "/src/app.ts", own: nook, to: [])
        XCTAssertEqual(added, [mono])
        // Listed once.
        XCTAssertNil(P.adding(file: mono + "/README.md", own: nook, to: [mono]))
    }

    func testOwnProjectAndFilesOutsideRepositoriesAddNothing() throws {
        let nook = try repo("nook")
        XCTAssertNil(P.adding(file: nook + "/src/a.swift", own: nook, to: []))
        let loose = base.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        XCTAssertNil(P.adding(file: loose.path + "/todo.md", own: nook, to: []))
        XCTAssertNil(P.adding(file: "relative/file.swift", own: nook, to: []))
    }

    func testWorktreeIsItsRepositorysProject() throws {
        let nook = try repo("nook")
        let tree = try worktree(of: nook, "nook-feature")
        XCTAssertEqual(P.root(of: tree + "/src"), nook)
        // A worktree session that edits its repository's main checkout stays in one project.
        XCTAssertNil(P.adding(file: nook + "/src/a.swift", own: tree, to: []))
        let mono = try repo("monorepo")
        XCTAssertEqual(P.adding(file: mono + "/src/b.ts", own: tree, to: []), [mono])
    }

    /// A file in a worktree of another project remembers that worktree, so the session panel shows the checkout the work
    /// is in; the list still names the project.
    func testFileInAnotherProjectsWorktreeRemembersThatCheckout() throws {
        let nook = try repo("nook")
        let mono = try repo("monorepo")
        let tree = try worktree(of: mono, "monorepo-feature")
        XCTAssertEqual(P.adding(file: tree + "/src/b.ts", own: nook, to: []), [tree])
        XCTAssertEqual(P.checkout(of: tree + "/src"), tree)
        XCTAssertEqual(P.root(of: tree), mono)
        // Its main checkout is another place to commit, so it gets its own entry.
        XCTAssertEqual(P.adding(file: mono + "/src/c.ts", own: nook, to: [tree]), [tree, mono])
        XCTAssertNil(P.adding(file: tree + "/README.md", own: nook, to: [tree]))
    }

    func testWrittenFilesFromHookInput() {
        XCTAssertEqual(P.writtenFiles(tool: "Edit", input: ["file_path": "/a/b.swift"], cwd: "/x"), ["/a/b.swift"])
        XCTAssertEqual(P.writtenFiles(tool: "write_file", input: ["file_path": "c.txt"], cwd: "/x"), ["/x/c.txt"])
        XCTAssertEqual(P.writtenFiles(tool: "Read", input: ["file_path": "/a/b.swift"], cwd: "/x"), [])
        let patch = "*** Begin Patch\n*** Update File: /m/src/a.ts\n@@\n-a\n+b\n*** Add File: ../other/new.md\n+hi\n*** End Patch"
        XCTAssertEqual(P.writtenFiles(tool: "apply_patch", input: ["input": patch], cwd: "/x/y"),
                       ["/m/src/a.ts", "/x/other/new.md"])
    }

    func testLabelAndNames() {
        XCTAssertEqual(P.label(own: "Nook", others: []), "Nook")
        XCTAssertEqual(P.label(own: "Nook", others: ["monorepo"]), "Nook + monorepo")
        XCTAssertEqual(P.label(own: "Nook", others: ["monorepo", "site", "docs"]), "Nook + monorepo +2")
        XCTAssertEqual(P.label(own: "Nook", others: ["monorepo", "site"], shown: 2), "Nook + monorepo + site")
        XCTAssertEqual(P.names(["/a/monorepo", "/b/nook", "/c/monorepo"], own: "nook") { ($0 as NSString).lastPathComponent },
                       ["monorepo"])
    }

    // MARK: Explicit multi-project selection (before start and mid-session)

    func testAddingAndRemovingExplicitProjects() throws {
        let nook = try repo("nook")
        let nookTree = try worktree(of: nook, "nook-wt")
        let api = try repo("api")
        let apiTree = try worktree(of: api, "api-wt")
        let web = try repo("web")

        // Trailing slashes normalize; invalid / root / home / primary / primary worktree are rejected.
        XCTAssertEqual(P.normalized(api + "/"), api)
        XCTAssertNil(P.adding(project: "", own: nook, to: []))
        XCTAssertNil(P.adding(project: "relative/path", own: nook, to: []))
        XCTAssertNil(P.adding(project: "/", own: nook, to: []))
        XCTAssertNil(P.adding(project: NSHomeDirectory(), own: nook, to: []))
        XCTAssertNil(P.adding(project: nook, own: nook, to: []))
        XCTAssertNil(P.adding(project: nookTree, own: nook, to: []))
        XCTAssertNil(P.adding(project: nook, own: nookTree, primary: nook, to: []))

        // Adding distinct projects works and deduplicates across checkouts of the same repo.
        let one = try XCTUnwrap(P.adding(project: api + "/", own: nookTree, primary: nook, to: []))
        XCTAssertEqual(one, [api])
        XCTAssertNil(P.adding(project: api, own: nookTree, primary: nook, to: one))
        XCTAssertNil(P.adding(project: apiTree, own: nookTree, primary: nook, to: one))

        let two = try XCTUnwrap(P.adding(project: web, own: nookTree, primary: nook, to: one))
        XCTAssertEqual(two, [api, web])

        // Removing matches either the exact path or another worktree of the same repository.
        XCTAssertNil(P.removing(project: nook, from: two))
        XCTAssertEqual(P.removing(project: apiTree, from: two), [web])
        XCTAssertEqual(P.removing(project: web, from: [web]), [])
    }

    func testSanitizedAndExistingAndLimit() throws {
        let primary = try repo("primary")
        var extras: [String] = []
        for i in 0..<(P.limit + 2) {
            extras.append(try repo("proj-\(i)"))
        }
        let sanitized = P.sanitized([primary, extras[0], extras[0] + "/"] + extras, own: primary)
        XCTAssertEqual(sanitized.count, P.limit)
        XCTAssertEqual(sanitized, Array(extras.prefix(P.limit)))

        let missing = base.appendingPathComponent("does-not-exist").path
        XCTAssertEqual(P.existing([extras[0], missing, extras[0] + "/", extras[1]]), [extras[0], extras[1]])
    }

    func testPendingNoteInitialMidSessionAddRemoveAndClear() throws {
        let primary = try repo("nook")
        let api = try repo("api")
        let web = try repo("web")
        let name: (String) -> String = { ($0 as NSString).lastPathComponent }

        // No extra projects initially -> no note.
        XCTAssertNil(P.pendingNote(current: [], told: nil, primary: primary, name: name))

        // Initial start with extra projects -> full initial note.
        let initial = try XCTUnwrap(P.pendingNote(current: [api], told: nil, primary: primary, name: name))
        XCTAssertTrue(initial.contains("multiple projects"))
        XCTAssertTrue(initial.contains("- api: \(api)"))
        // Once told, no repeated note.
        XCTAssertNil(P.pendingNote(current: [api], told: [api], primary: primary, name: name))

        // Mid-session addition -> mentions added project and lists all currently attached.
        let added = try XCTUnwrap(P.pendingNote(current: [api, web], told: [api], primary: primary, name: name))
        XCTAssertTrue(added.contains("Additional project(s) attached"))
        XCTAssertTrue(added.contains("web (\(web))"))
        XCTAssertTrue(added.contains("- api: \(api)"))
        XCTAssertTrue(added.contains("- web: \(web)"))

        // Mid-session removal -> mentions removed project and lists remaining.
        let removed = try XCTUnwrap(P.pendingNote(current: [web], told: [api, web], primary: primary, name: name))
        XCTAssertTrue(removed.contains("Additional project(s) removed"))
        XCTAssertTrue(removed.contains("api (\(api))"))
        XCTAssertTrue(removed.contains("- web: \(web)"))

        // Removing the last project -> tells agent to focus on primary.
        let cleared = try XCTUnwrap(P.pendingNote(current: [], told: [web], primary: primary, name: name))
        XCTAssertTrue(cleared.contains("No additional projects are currently attached"))

        // Context envelope hides the note from the visible prompt.
        let wrapped = P.attachNote(initial, to: "Check API types")
        XCTAssertEqual(ContextRefs.visible(wrapped), "Check API types")
        XCTAssertTrue(wrapped.contains("<nook_context>"))
        XCTAssertTrue(wrapped.contains("- api: \(api)"))
    }

    func testWorkspaceRunAttachedAndAllOtherProjects() throws {
        let primary = try repo("nook")
        let api = try repo("api")
        let web = try repo("web")
        let docs = try repo("docs")
        var run = TestData.run(status: .completed, project: primary)
        run.extraProjects = [api, web]
        run.otherProjects = [web, docs]

        XCTAssertEqual(run.attachedProjects, [api, web])
        XCTAssertEqual(run.allOtherProjects, [api, web, docs])
    }

    func testProviderAdditionalDirectoryArgumentsAcrossAllProviders() throws {
        let api = try repo("api")
        let web = try repo("web")
        let dirs = [api, web]

        for provider in RunProvider.allCases {
            let args = AgentCommand.additionalDirectoryArguments(provider, directories: dirs)
            switch provider.capabilities.additionalDirectories {
            case .launchFlag(let flag):
                XCTAssertEqual(args, [flag, api, flag, web], "Expected \(flag) pairs for \(provider.rawValue)")
            case .launchListFlag(let flag):
                XCTAssertEqual(args, [flag, "\(api),\(web)"], "Expected \(flag) list for \(provider.rawValue)")
            case .codexWritableRoots:
                // Codex uses writableRoots in app-server and `--add-dir` in `codex exec` fallback.
                XCTAssertEqual(args, ["--add-dir", api, "--add-dir", web])
            case .openCodeRules, .contextOnly:
                XCTAssertEqual(args, [], "Expected no CLI flag for \(provider.rawValue)")
            }
        }

        // Verify exact provider capabilities mapping.
        XCTAssertEqual(RunProvider.claude.capabilities.additionalDirectories, .launchFlag("--add-dir"))
        XCTAssertEqual(RunProvider.codex.capabilities.additionalDirectories, .codexWritableRoots)
        XCTAssertEqual(RunProvider.gemini.capabilities.additionalDirectories, .launchListFlag("--include-directories"))
        XCTAssertEqual(RunProvider.opencode.capabilities.additionalDirectories, .openCodeRules)
        XCTAssertEqual(RunProvider.antigravity.capabilities.additionalDirectories, .contextOnly)
        XCTAssertEqual(RunProvider.cursor.capabilities.additionalDirectories, .contextOnly)
        XCTAssertEqual(RunProvider.grok.capabilities.additionalDirectories, .contextOnly)
        XCTAssertEqual(RunProvider.pi.capabilities.additionalDirectories, .contextOnly)
        XCTAssertEqual(RunProvider.acp.capabilities.additionalDirectories, .contextOnly)

        // Gemini ACP launch receives `--include-directories`.
        let geminiAcp = AcpLaunch.arguments(.gemini, permission: .acceptEdits, additionalDirectories: dirs)
        XCTAssertTrue(geminiAcp.contains("--include-directories"))
        XCTAssertTrue(geminiAcp.contains("\(api),\(web)"))

        // Claude stream-json spec receives `--add-dir` per extra project.
        let claudeSpec = AgentCommand.spec(AgentCommand.Input(
            provider: .claude,
            executable: "/usr/local/bin/claude",
            prompt: "hi",
            model: "",
            mode: .agent,
            permission: .acceptEdits,
            instructions: "",
            workingDirectory: base.path,
            accountEnvironment: [:],
            runID: UUID(),
            additionalDirectories: dirs
        ))
        XCTAssertEqual(claudeSpec.arguments.filter { $0 == "--add-dir" }.count, 2)
        XCTAssertTrue(claudeSpec.arguments.contains(api))
        XCTAssertTrue(claudeSpec.arguments.contains(web))
    }

    func testCodexWritableRootsForAdditionalDirectories() throws {
        let primary = try repo("nook")
        let api = try repo("api")

        let edits = CodexRPC.policy(mode: .agent, permission: .acceptEdits, cwd: primary, additionalDirectories: [api])
        XCTAssertEqual(edits.sandbox["type"] as? String, "workspaceWrite")
        let roots = try XCTUnwrap(edits.sandbox["writableRoots"] as? [String])
        XCTAssertEqual(roots, [primary, api])

        let auto = CodexRPC.policy(mode: .agent, permission: .auto, cwd: primary, additionalDirectories: [api])
        XCTAssertEqual(auto.sandbox["writableRoots"] as? [String], [primary, api])

        // Plan, ask, and bypass keep their own sandbox policies without writableRoots.
        let plan = CodexRPC.policy(mode: .plan, permission: .acceptEdits, cwd: primary, additionalDirectories: [api])
        XCTAssertEqual(plan.sandbox["type"] as? String, "readOnly")
        XCTAssertNil(plan.sandbox["writableRoots"])

        let ask = CodexRPC.policy(mode: .agent, permission: .ask, cwd: primary, additionalDirectories: [api])
        XCTAssertEqual(ask.sandbox["type"] as? String, "readOnly")
        XCTAssertNil(ask.sandbox["writableRoots"])

        let bypass = CodexRPC.policy(mode: .agent, permission: .bypass, cwd: primary, additionalDirectories: [api])
        XCTAssertEqual(bypass.sandbox["type"] as? String, "dangerFullAccess")
        XCTAssertNil(bypass.sandbox["writableRoots"])

        let turnParams = CodexRPC.turnStartParams(threadID: "t1", text: "go", cwd: primary, model: "gpt-5",
                                                  mode: .agent, permission: .acceptEdits, planModel: nil,
                                                  additionalDirectories: [api])
        let turnSandbox = try XCTUnwrap(turnParams["sandboxPolicy"] as? [String: Any])
        XCTAssertEqual(turnSandbox["writableRoots"] as? [String], [primary, api])
    }

    func testOpenCodeExternalDirectoryRules() throws {
        let api = try repo("api")

        let editsRules = OpenCodeServe.rules(permission: .acceptEdits, mode: .agent, grants: [], bridgeServer: nil,
                                             additionalDirectories: [api])
        XCTAssertTrue(editsRules.contains(OpenCodeServe.Rule(action: "external_directory", resource: api, effect: "allow")))
        XCTAssertTrue(editsRules.contains(OpenCodeServe.Rule(action: "external_directory", resource: api + "/*", effect: "allow")))

        // Plan mode keeps `edit` deny after external_directory allow rules.
        let planRules = OpenCodeServe.rules(permission: .acceptEdits, mode: .plan, grants: [], bridgeServer: nil,
                                            additionalDirectories: [api])
        XCTAssertEqual(planRules.last, OpenCodeServe.Rule(action: "edit", resource: "*", effect: "deny"))

        // Ask mode does not auto-allow external directories.
        let askRules = OpenCodeServe.rules(permission: .ask, mode: .agent, grants: [], bridgeServer: nil,
                                           additionalDirectories: [api])
        XCTAssertFalse(askRules.contains(where: { $0.action == "external_directory" && $0.effect == "allow" }))
    }
}
