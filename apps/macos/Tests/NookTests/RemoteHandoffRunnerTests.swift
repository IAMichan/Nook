import XCTest

/// `HandoffRunner` against repositories and folders of its own on this computer: both "places" are folders here, so the
/// git route, the rsync copy and the conversation import run for real without any machine.
final class RemoteHandoffRunnerTests: XCTestCase {
    private var root: URL!
    private var git: GitService!

    override func setUpWithError() throws {
        guard let found = GitService.locate() else { throw XCTSkip("no git") }
        git = found
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nook-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func run(_ arguments: [String], in directory: String) throws -> String {
        try git.run(["-c", "user.name=Nook", "-c", "user.email=nook@example.com", "-c", "commit.gpgsign=false"] + arguments, in: directory)
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func write(_ text: String, to file: String) throws {
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
    }

    /// An origin, a clone where the session works (on a branch, with changes and a new file), and a second clone: the
    /// project's checkout on the new place.
    private func repositories() throws -> (source: String, target: String) {
        try FileManager.default.createDirectory(atPath: path("origin.git"), withIntermediateDirectories: true)
        try run(["init", "--bare", "-q", "-b", "main"], in: path("origin.git"))
        try FileManager.default.createDirectory(atPath: path("seed"), withIntermediateDirectories: true)
        try run(["init", "-q", "-b", "main"], in: path("seed"))
        try write("one\n", to: path("seed/a.txt"))
        try write("gone soon\n", to: path("seed/b.txt"))
        try run(["add", "-A"], in: path("seed"))
        try run(["commit", "-qm", "first"], in: path("seed"))
        try run(["remote", "add", "origin", path("origin.git")], in: path("seed"))
        try run(["push", "-q", "origin", "main"], in: path("seed"))
        try run(["clone", "-q", path("origin.git"), path("source")], in: root.path)
        try run(["clone", "-q", path("origin.git"), path("target")], in: root.path)
        try run(["checkout", "-q", "-b", "nook/fix"], in: path("source"))
        try write("two\n", to: path("source/a.txt"))
        try run(["commit", "-qam", "on the branch"], in: path("source"))
        // Work in progress: a change, a deletion and a new file.
        try write("three\n", to: path("source/a.txt"))
        try FileManager.default.removeItem(atPath: path("source/b.txt"))
        try write("new\n", to: path("source/new.txt"))
        return (path("source"), path("target"))
    }

    private func job(source: String, target: String?, session: UUID = UUID(), route: ConversationImportRoute = .none,
                     providerSession: String? = nil, agentHome: String = "") -> HandoffJob {
        HandoffJob(session: session, sourceDirectory: source, sourceRoot: source, sourceRemote: nil, sourceGit: git,
                   targetRemote: nil, targetGit: git, targetRepo: target, branch: "nook/fix", worktreeRootHere: path("worktrees"),
                   reserved: [], repoName: "app", slug: "fix", route: route, providerSession: providerSession,
                   localAgentHome: agentHome)
    }

    func testTheWorkInProgressTravelsOnATemporaryBranchAndIsUncommittedAgain() throws {
        let (source, target) = try repositories()
        let session = UUID()
        let outcome = try HandoffRunner.perform(job(source: source, target: target, session: session))
        XCTAssertEqual(outcome.transfer, .git, outcome.gitFailure ?? "")
        XCTAssertEqual(outcome.folder, path("worktrees/app/fix"))
        XCTAssertEqual(outcome.branch, "nook/fix")
        XCTAssertEqual(outcome.repoRoot, target)
        let folder = outcome.folder
        XCTAssertEqual(try String(contentsOfFile: folder + "/a.txt", encoding: .utf8), "three\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/b.txt"))
        XCTAssertEqual(try String(contentsOfFile: folder + "/new.txt", encoding: .utf8), "new\n")
        // The branch has the session's commits; the work in progress is changes again, not a commit.
        XCTAssertEqual(try run(["log", "-1", "--format=%s"], in: folder).trimmingCharacters(in: .whitespacesAndNewlines), "on the branch")
        let status = try run(["status", "--porcelain"], in: folder)
        XCTAssertTrue(status.contains(" M a.txt") && status.contains(" D b.txt") && status.contains("?? new.txt"), status)
        // Nothing is left behind: not the temporary branch on the remote, nor the refs on either side.
        XCTAssertEqual(try run(["ls-remote", "--heads", "origin", RemoteHandoff.handoffBranch(session)], in: source), "")
        XCTAssertEqual(try run(["for-each-ref", "refs/nook/handoff"], in: source), "")
        XCTAssertEqual(try run(["for-each-ref", "refs/nook/handoff"], in: target), "")
        // The source keeps its own work as it was.
        XCTAssertEqual(try String(contentsOfFile: source + "/a.txt", encoding: .utf8), "three\n")
    }

    func testABranchOfTheSameNameThereIsNeverReset() throws {
        let (source, target) = try repositories()
        try run(["branch", "nook/fix"], in: target)
        let session = UUID()
        let outcome = try HandoffRunner.perform(job(source: source, target: target, session: session))
        XCTAssertEqual(outcome.transfer, .git)
        XCTAssertEqual(outcome.branch, RemoteHandoff.branchName("nook/fix", existsThere: true, session: session))
        XCTAssertEqual(try run(["log", "-1", "--format=%s", "nook/fix"], in: target).trimmingCharacters(in: .whitespacesAndNewlines), "first")
    }

    func testWithoutASharedRemoteTheFolderIsCopiedWithoutIgnoredFiles() throws {
        let (source, _) = try repositories()
        try write("build/\n", to: source + "/.gitignore")
        try write("big\n", to: source + "/build/out.bin")
        let outcome = try HandoffRunner.perform(job(source: source, target: nil))
        XCTAssertEqual(outcome.transfer, .copy)
        XCTAssertEqual(try String(contentsOfFile: outcome.folder + "/a.txt", encoding: .utf8), "three\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outcome.folder + "/build/out.bin"))
        XCTAssertEqual(outcome.repoRoot.map { ($0 as NSString).resolvingSymlinksInPath },
                       (outcome.folder as NSString).resolvingSymlinksInPath, "a clone's .git goes along")
        XCTAssertEqual(outcome.branch, "nook/fix")
    }

    func testClaudesConversationIsFiledUnderTheNewFolder() throws {
        let (source, target) = try repositories()
        let home = path("claude-home")
        let file = home + "/projects/" + ConversationPaths.claudeProjectFolder(cwd: source) + "/s-1.jsonl"
        try write("{\"type\":\"user\"}\n", to: file)
        let outcome = try HandoffRunner.perform(job(source: source, target: target, route: .claudeProjects,
                                                    providerSession: "s-1", agentHome: home))
        XCTAssertEqual(outcome.session, "s-1")
        let copied = home + "/projects/" + ConversationPaths.claudeProjectFolder(cwd: outcome.folder) + "/s-1.jsonl"
        XCTAssertEqual(try String(contentsOfFile: copied, encoding: .utf8), "{\"type\":\"user\"}\n")

        // A conversation that is not there: the new place starts from a summary.
        let missing = try HandoffRunner.perform(job(source: source, target: target, route: .claudeProjects,
                                                    providerSession: "nope", agentHome: home))
        XCTAssertNil(missing.session)
    }
}
