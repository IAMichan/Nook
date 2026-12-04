import XCTest

/// The git answers Nook keeps or skips: a snapshot of a turn that changed nothing, and the count of git processes saved.
final class GitCachesTests: XCTestCase {
    private var repo: URL!
    private var git: GitService!
    /// The same git behind a script that writes each command to `log`: how many processes a read takes.
    private var counted: GitService!
    private var log: URL!
    private var scratch: URL!

    override func setUpWithError() throws {
        guard let service = GitService.locate() else { throw XCTSkip("git not available") }
        git = service
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("nook-gitcache-\(UUID().uuidString)")
        repo = scratch.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        log = scratch.appendingPathComponent("git.log")
        let wrapper = scratch.appendingPathComponent("git")
        try "#!/bin/sh\necho \"$*\" >> '\(log.path)'\nexec '\(service.executable)' \"$@\"\n"
            .write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        counted = GitService(executable: wrapper.path)
        try git.run(["init", "-q", "-b", "main"], in: repo.path)
        try write("a.txt", "one\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "a"], in: repo.path)
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// The git commands run since the last call.
    private func commands() -> [String] {
        defer { try? FileManager.default.removeItem(at: log) }
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    private func resolve(_ ref: String) throws -> String {
        try git.run(["rev-parse", ref], in: repo.path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Checkpoints

    func testReusableSnapshot() {
        let last = CheckpointReuse.Snapshot(head: "h1", tree: "t1", commit: "c1")
        XCTAssertEqual(CheckpointReuse.reusable(tree: "t0", head: "h1", headTree: "t0", last: last), "h1", "the files are HEAD's")
        XCTAssertEqual(CheckpointReuse.reusable(tree: "t1", head: "h1", headTree: "t0", last: last), "c1", "nothing changed since")
        XCTAssertNil(CheckpointReuse.reusable(tree: "t2", head: "h1", headTree: "t0", last: last), "the files changed")
        XCTAssertNil(CheckpointReuse.reusable(tree: "t1", head: "h2", headTree: "t0", last: last), "HEAD moved: a new parent")
        XCTAssertNil(CheckpointReuse.reusable(tree: "t1", head: nil, headTree: nil, last: nil))
        XCTAssertEqual(CheckpointReuse.reusable(tree: "t1", head: nil, headTree: nil,
                                                last: .init(head: nil, tree: "t1", commit: "c0")), "c0", "before the first commit")
    }

    func testATurnThatChangedNothingMakesNoNewCommit() throws {
        let session = UUID()
        try write("a.txt", "two\n")
        let first = try counted.checkpoint(repo.path, ref: GitService.checkpointRef(session: session, index: 0))
        let made = commands()
        XCTAssertTrue(made.contains { $0.contains("commit-tree") })

        // The next turn only answered a question: the same snapshot, one git process fewer, no new object.
        let second = try counted.checkpoint(repo.path, ref: GitService.checkpointRef(session: session, index: 1))
        let reused = commands()
        XCTAssertEqual(second, first)
        XCTAssertFalse(reused.contains { $0.contains("commit-tree") })
        XCTAssertEqual(reused.count, made.count - 1, "before: \(made.count) git processes, after: \(reused.count)")
        XCTAssertEqual(try resolve(GitService.checkpointRef(session: session, index: 1)), first)

        // A change makes a new commit again, on the same parent.
        try write("a.txt", "three\n")
        let third = try counted.checkpoint(repo.path, ref: GitService.checkpointRef(session: session, index: 2))
        XCTAssertNotEqual(third, first)
        XCTAssertEqual(try resolve(third + "^"), try resolve("HEAD"))
    }

    func testCleanFilesPointAtHead() throws {
        let ref = GitService.checkpointRef(session: UUID(), index: 0)
        let commit = try git.checkpoint(repo.path, ref: ref)
        XCTAssertEqual(commit, try resolve("HEAD"), "the files are exactly HEAD's: the snapshot is HEAD, as for a fresh worktree")
        try write("a.txt", "changed\n")
        try git.restore(repo.path, to: ref)
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("a.txt"), encoding: .utf8), "one\n")
    }

    func testRemovedRefsAreNotReused() throws {
        let session = UUID()
        try write("a.txt", "two\n")
        let first = GitService.checkpointRef(session: session, index: 0)
        let commit = try git.checkpoint(repo.path, ref: first)
        git.removeCheckpointRefs(repo.path, refs: [first])
        XCTAssertNil(CheckpointReuse.memo[CheckpointReuse.key(directory: repo.path, remote: nil)])
        // Made again, and kept by the new ref.
        let second = GitService.checkpointRef(session: session, index: 1)
        let again = try counted.checkpoint(repo.path, ref: second)
        XCTAssertTrue(commands().contains { $0.contains("commit-tree") })
        XCTAssertEqual(try resolve(second), again)
        XCTAssertEqual(try resolve(again + "^{tree}"), try resolve(commit + "^{tree}"))
    }
}
