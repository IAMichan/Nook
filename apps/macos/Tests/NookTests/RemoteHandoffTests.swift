import XCTest

final class RemoteHandoffTests: XCTestCase {
    private func run(project: String, repo: String? = nil, remote: RemoteTarget? = nil) -> WorkspaceRun {
        var run = WorkspaceRun(id: UUID(), title: "t", task: "t", provider: .claude, profileID: "p", model: "", resolvedModel: nil,
                               mode: .agent, permission: .acceptEdits, isolation: .folder, projectPath: project,
                               workingDirectory: project, repoRoot: repo, branch: nil, baseBranch: nil, worktreePath: nil,
                               instructions: "", status: .completed, statusDetail: nil, providerSessionID: nil, createdAt: Date(),
                               updatedAt: Date(), archived: false, usage: RunUsage(), turnStartedAt: nil, reviewedAt: nil,
                               lastChangeAt: nil, changedFiles: nil)
        run.remote = remote
        return run
    }

    // MARK: Conversation paths per agent

    func testClaudeFilesAProjectUnderItsFolderWithEveryOtherCharacterAsADash() {
        XCTAssertEqual(ConversationPaths.claudeProjectFolder(cwd: "/Users/me/app"), "-Users-me-app")
        XCTAssertEqual(ConversationPaths.claudeProjectFolder(cwd: "/home/me/.nook/worktrees/app/fix_bug"),
                       "-home-me--nook-worktrees-app-fix-bug")
        // One dash per UTF-16 unit, as Claude Code's own replace does.
        XCTAssertEqual(ConversationPaths.claudeProjectFolder(cwd: "/a/é"), "-a--")
        XCTAssertEqual(ConversationPaths.claudeProjectFolder(cwd: "/a/😀"), "-a---")
    }

    func testPiFilesASessionUnderItsFolderBetweenDoubleDashes() {
        XCTAssertEqual(ConversationPaths.piFolder(cwd: "/Users/me/app"), "--Users-me-app--")
        XCTAssertEqual(ConversationPaths.piFolder(cwd: "/srv/my app:v2"), "--srv-my app-v2--")
    }

    func testTheConversationGoesToTheAgentsFolderForTheNewPlace() {
        let claude = ConversationPaths.target(.claudeProjects, agentHome: "/home/me/.claude", cwd: "/home/me/.nook/worktrees/app/x",
                                              session: "abc", sourceFile: "/Users/me/.claude/projects/-Users-me-app/abc.jsonl")
        XCTAssertEqual(claude?.path, "/home/me/.claude/projects/-home-me--nook-worktrees-app-x/abc.jsonl")
        XCTAssertEqual(claude?.session, "abc")

        // Codex keeps the date folders: it finds the file by its thread id, and lists by date.
        let codex = ConversationPaths.target(.codexRollouts, agentHome: "/home/me/.codex/", cwd: "/w",
                                             session: "019a-uuid",
                                             sourceFile: "/Users/me/.codex/sessions/2026/12/04/rollout-2026-12-04T10-00-00-019a-uuid.jsonl")
        XCTAssertEqual(codex?.path, "/home/me/.codex/sessions/2026/12/04/rollout-2026-12-04T10-00-00-019a-uuid.jsonl")
        XCTAssertEqual(codex?.session, "019a-uuid")

        // Pi resumes from the file itself: the new session id is the new path.
        let pi = ConversationPaths.target(.piSessions, agentHome: "/Users/me/.pi/agent", cwd: "/Users/me/app",
                                          session: "/home/me/.pi/agent/sessions/--srv-app--/2026_x.jsonl",
                                          sourceFile: "/home/me/.pi/agent/sessions/--srv-app--/2026_x.jsonl")
        XCTAssertEqual(pi?.path, "/Users/me/.pi/agent/sessions/--Users-me-app--/2026_x.jsonl")
        XCTAssertEqual(pi?.session, pi?.path)

        XCTAssertNil(ConversationPaths.target(.none, agentHome: "/h", cwd: "/w", session: "s", sourceFile: "/f"))
        XCTAssertNil(ConversationPaths.target(.claudeProjects, agentHome: "/h", cwd: "/w", session: "s", sourceFile: " "))
    }

    func testEachAgentsRouteFollowsItsCapability() {
        XCTAssertEqual(RunProvider.claude.capabilities.conversationImport, .claudeProjects)
        XCTAssertEqual(RunProvider.codex.capabilities.conversationImport, .codexRollouts)
        XCTAssertEqual(RunProvider.pi.capabilities.conversationImport, .piSessions)
        for provider in [RunProvider.gemini, .antigravity, .opencode, .cursor, .grok, .acp] {
            XCTAssertEqual(provider.capabilities.conversationImport, .none, provider.rawValue)
        }
        XCTAssertEqual(ConversationPaths.agentHome(.claudeProjects, home: "/home/me"), "/home/me/.claude")
        XCTAssertEqual(ConversationPaths.agentHome(.codexRollouts, home: "/home/me/"), "/home/me/.codex")
        XCTAssertEqual(ConversationPaths.agentHome(.piSessions, home: "/home/me"), "/home/me/.pi/agent")
        XCTAssertNil(ConversationPaths.agentHome(.none, home: "/home/me"))
        XCTAssertNil(ConversationPaths.findScript(.none))
    }

    /// The find and write scripts against a folder of their own, the way they run on every place (`sh -c`).
    func testTheScriptsFindAndWriteTheConversationFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nook-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent(".claude/projects/-elsewhere")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: claude.appendingPathComponent("s1.jsonl"))
        let codex = root.appendingPathComponent(".codex/sessions/2026/12/04")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: codex.appendingPathComponent("rollout-2026-12-04T10-00-00-t1.jsonl"))

        func find(_ route: ConversationImportRoute, home: String, session: String, cwd: String) throws -> String {
            let script = try XCTUnwrap(ConversationPaths.findScript(route))
            let arguments = ["-c", script, "sh"] + ConversationPaths.findArguments(route, agentHome: home, session: session, cwd: cwd)
            return try ProcessRunner.run("/bin/sh", arguments, timeout: 20).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Not under the folder it ran in, but under another project folder: found all the same.
        XCTAssertEqual(try find(.claudeProjects, home: root.path + "/.claude", session: "s1", cwd: "/Users/me/app"),
                       claude.appendingPathComponent("s1.jsonl").path)
        XCTAssertEqual(try find(.claudeProjects, home: root.path + "/.claude", session: "missing", cwd: "/x"), "")
        XCTAssertEqual(try find(.codexRollouts, home: root.path + "/.codex", session: "t1", cwd: "/x"),
                       codex.appendingPathComponent("rollout-2026-12-04T10-00-00-t1.jsonl").path)
        XCTAssertEqual(try find(.piSessions, home: root.path, session: codex.appendingPathComponent("rollout-2026-12-04T10-00-00-t1.jsonl").path, cwd: "/x"),
                       codex.appendingPathComponent("rollout-2026-12-04T10-00-00-t1.jsonl").path)

        let target = root.appendingPathComponent("new/deep/file.jsonl").path
        let written = try ProcessRunner.run("/bin/sh", ["-c", ConversationPaths.writeScript, "sh", target], stdin: Data("line\n".utf8), timeout: 20)
        XCTAssertEqual(written.status, 0)
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "line\n")
    }

    func testPiAndCodexHeadersNameTheNewFolder() throws {
        let pi = Data((#"{"type":"session","id":"x","cwd":"/home/me/app","version":3}"# + "\n"
                       + #"{"type":"message","cwd":"/home/me/app"}"# + "\n").utf8)
        let moved = String(decoding: ConversationPaths.rebased(.piSessions, data: pi, cwd: "/Users/me/w/app"), as: UTF8.self)
        let lines = moved.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(header["cwd"] as? String, "/Users/me/w/app")
        XCTAssertEqual(header["id"] as? String, "x")
        XCTAssertEqual(lines[1], #"{"type":"message","cwd":"/home/me/app"}"#, "only the header changes")

        let codex = Data(#"{"timestamp":"t","type":"session_meta","payload":{"id":"t1","cwd":"/a"}}"#.utf8)
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: ConversationPaths.rebased(.codexRollouts, data: codex, cwd: "/b")) as? [String: Any])
        XCTAssertEqual((meta["payload"] as? [String: Any])?["cwd"] as? String, "/b")

        // Anything else stays byte for byte.
        let claude = Data(#"{"type":"session","cwd":"/a"}"#.utf8)
        XCTAssertEqual(ConversationPaths.rebased(.claudeProjects, data: claude, cwd: "/b"), claude)
        let notHeader = Data("not json\n".utf8)
        XCTAssertEqual(ConversationPaths.rebased(.piSessions, data: notHeader, cwd: "/b"), notHeader)
        let otherType = Data(#"{"type":"message","cwd":"/a"}"#.utf8)
        XCTAssertEqual(ConversationPaths.rebased(.piSessions, data: otherType, cwd: "/b"), otherType)
    }

    // MARK: Worktree state

    func testGitOnlyWhenBothPlacesShareTheRemote() {
        XCTAssertEqual(RemoteHandoff.transfer(sourceRemote: "git@github.com:me/app.git", targetRemote: "https://github.com/me/app"), .git)
        XCTAssertEqual(RemoteHandoff.transfer(sourceRemote: "git@github.com:me/app.git", targetRemote: "git@github.com:me/other.git"), .copy)
        XCTAssertEqual(RemoteHandoff.transfer(sourceRemote: nil, targetRemote: "git@github.com:me/app.git"), .copy)
        XCTAssertEqual(RemoteHandoff.transfer(sourceRemote: "git@github.com:me/app.git", targetRemote: "  "), .copy)
        XCTAssertEqual(RemoteHandoff.transfer(sourceRemote: "/srv/git/app", targetRemote: "/srv/git/app"), .git)
    }

    func testTheBranchThereIsNeverReset() {
        let id = UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789")!
        XCTAssertEqual(RemoteHandoff.handoffBranch(id), "nook/handoff/abcdef01")
        XCTAssertEqual(RemoteHandoff.handoffRef(id), "refs/nook/handoff/abcdef01-2345-6789-abcd-ef0123456789")
        XCTAssertEqual(RemoteHandoff.branchName("nook/fix", existsThere: false, session: id), "nook/fix")
        XCTAssertEqual(RemoteHandoff.branchName("nook/fix", existsThere: true, session: id), "nook/fix-moved-abcd")
        XCTAssertEqual(RemoteHandoff.branchName(nil, existsThere: false, session: id), "nook/moved-abcdef01")
    }

    func testTheLocalProjectOfASessionThere() {
        var box = RemoteMachine(name: "box", host: "me@box")
        box.remember(folder: "/home/me/app", for: "/Users/me/app")
        let target = RemoteTarget(machine: box, directory: "/home/me/.nook/worktrees/app/x")
        XCTAssertEqual(RemoteHandoff.localProject(of: run(project: "/Users/me/app", repo: "/Users/me/app/"), machine: nil), "/Users/me/app/")
        XCTAssertEqual(RemoteHandoff.localProject(of: run(project: "/home/me/app/", repo: "/home/me/app", remote: target), machine: box),
                       "/Users/me/app")
        XCTAssertNil(RemoteHandoff.localProject(of: run(project: "/srv/other", remote: target), machine: box))
    }

    func testRsyncCopiesTheFolderWithoutIgnoredFilesOrAWorktreePointer() {
        XCTAssertEqual(RemoteHandoff.rsyncArguments(source: "/Users/me/app", destination: "box:/home/me/w", shell: "ssh -p 2", skipGitFile: true),
                       ["-a", "--filter=:- .gitignore", "--exclude=/.git", "-e", "ssh -p 2", "/Users/me/app/", "box:/home/me/w/"])
        XCTAssertEqual(RemoteHandoff.rsyncArguments(source: "/a/", destination: "/b", shell: nil, skipGitFile: false),
                       ["-a", "--filter=:- .gitignore", "/a/", "/b/"])
        let shell = RemoteHandoff.sshCommand(port: 2222, identityFile: "~/.ssh/box", password: false)
        XCTAssertTrue(shell.hasPrefix("/usr/bin/ssh -o BatchMode=yes"), shell)
        XCTAssertTrue(shell.contains("-p 2222 -i '~/.ssh/box' -o IdentitiesOnly=yes"), shell)
        XCTAssertTrue(RemoteHandoff.sshCommand(port: nil, identityFile: nil, password: true).contains("BatchMode=no"))
    }

    func testThePlacesASessionCanMoveTo() {
        let a = RemoteMachine(id: "a", name: "a", host: "a"), b = RemoteMachine(id: "b", name: "b", host: "b", passwordLogin: true)
        XCTAssertEqual(HandoffPlace.targets(from: .thisMac, machines: [a, b], unlocked: { _ in true }), [.machine("a"), .machine("b")])
        XCTAssertEqual(HandoffPlace.targets(from: .machine("a"), machines: [a, b], unlocked: { !$0.usesPassword }), [.thisMac])
        XCTAssertEqual(HandoffPlace.of(run(project: "/x")), .thisMac)
        XCTAssertEqual(HandoffPlace.of(run(project: "/x", remote: RemoteTarget(machine: a, directory: "~"))), .machine("a"))
    }
}
