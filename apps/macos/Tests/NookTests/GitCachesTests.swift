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

    func testHeadAndItsTreeComeFromOneReadingOfHead() throws {
        let parsed = GitService.headAndTree("commit aaa111\nbbb222\n")
        XCTAssertEqual(parsed.head, "aaa111")
        XCTAssertEqual(parsed.tree, "bbb222")
        XCTAssertNil(GitService.headAndTree("").head, "unborn HEAD")
        XCTAssertNil(GitService.headAndTree("aaa111\nbbb222\n").tree, "not rev-list's shape")
        let output = try git.run(["rev-list", "--max-count=1", "--format=%T", "HEAD", "--"], in: repo.path)
        let real = GitService.headAndTree(output)
        XCTAssertEqual(real.head, try resolve("HEAD"))
        XCTAssertEqual(real.tree, try resolve("HEAD^{tree}"))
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

    // MARK: Diffs in one pass

    func testRawNumstatParser() {
        let text = ":100644 100644 aaa bbb M\0a.txt\0:000000 100644 000 ccc A\0new file.txt\0"
            + ":100644 100644 ddd ddd R100\0old.txt\0moved.txt\0:100644 000000 eee 000 D\0gone.bin\0"
            + "2\t1\ta.txt\0" + "3\t0\tnew file.txt\0" + "0\t0\t\0old.txt\0moved.txt\0" + "-\t-\tgone.bin\0"
        let files = GitService.parseRawNumstat(text)
        XCTAssertEqual(files.map(\.path), ["a.txt", "new file.txt", "moved.txt", "gone.bin"])
        XCTAssertEqual(files.map(\.kind), [.modified, .added, .renamed, .deleted])
        XCTAssertEqual(files[2].oldPath, "old.txt")
        XCTAssertEqual(files[0].added, 2)
        XCTAssertEqual(files[0].removed, 1)
        XCTAssertEqual(files[1].added, 3)
        XCTAssertNil(files[3].added, "binary")
        XCTAssertTrue(GitService.parseRawNumstat("").isEmpty)
    }

    func testChangesSinceAReadTakeOneDiff() throws {
        let base = try resolve("HEAD")
        try write("a.txt", "one\ntwo\n")
        try write("b.txt", "b\n")
        try git.run(["mv", "a.txt", "c.txt"], in: repo.path)
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "b"], in: repo.path)
        try write("b.txt", "b\nmore\n")
        try write("untracked.txt", "u\n")
        let status = try git.status(repo.path)
        _ = commands()

        let files = try counted.changes(repo.path, since: base, status: status)
        XCTAssertEqual(commands().count, 1, "before: --name-status and --numstat, two processes")
        // The same as the two separate reads gave.
        var expected = GitService.parseNameStatus(try git.run(["diff", "--name-status", "-z", "-M", base], in: repo.path))
        let counts = GitService.parseNumstat(try git.run(["diff", "--numstat", "-z", "-M", base], in: repo.path))
        for index in expected.indices {
            expected[index].added = counts[expected[index].path]?.added
            expected[index].removed = counts[expected[index].path]?.removed
        }
        expected += status.files.filter { $0.kind == .untracked && !expected.map(\.path).contains($0.path) }
        XCTAssertEqual(files, expected)
        XCTAssertTrue(files.contains { $0.kind == .renamed && $0.path == "c.txt" && $0.oldPath == "a.txt" })
    }

    func testTurnDiffOfManyFilesIsOneBatch() throws {
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
        for name in ["sub/keep.txt", "sub/edit.txt", "sub/gone.txt", "sub/old.txt", "sub/with space.txt", "sub/caf\u{e9}.txt",
                     "sub/deep/x.txt", "top.txt"] {
            try write(name, "\(name)\nline\n")
        }
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "files"], in: repo.path)
        let before = GitService.checkpointRef(session: UUID(), index: 0)
        try git.checkpoint(repo.path, ref: before)
        try write("sub/edit.txt", "changed\n")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("sub/gone.txt"))
        try git.run(["mv", "sub/old.txt", "sub/new.txt"], in: repo.path)
        try write("sub/with space.txt", "spaced\n")
        try write("sub/caf\u{e9}.txt", "accent\n")
        try write("sub/deep/x.txt", "deeper\n")
        try write("sub/added.txt", "fresh\n")
        try write("top.txt", "top\n")
        let after = GitService.checkpointRef(session: UUID(), index: 1)
        try git.checkpoint(repo.path, ref: after)

        let directory = repo.appendingPathComponent("sub").path
        let paths = ["edit.txt", "keep.txt", "gone.txt", "old.txt", "new.txt", "with space.txt", "caf\u{e9}.txt", "deep",
                     "added.txt", "../top.txt", directory + "/edit.txt", "missing.txt"]
        // Names git quotes and folders make the batch unsure: what it cannot place is read on its own.
        let plain = paths.filter { $0 != "deep" && !GitService.needsQuoting($0) }
        for to in [after, nil] as [String?] {
            // Unsure: the quoted name, the folder, and the files without a section (unchanged, missing, and against the
            // files as they are now the untracked new one); each of those is read alone.
            for (list, expected) in [(paths, to == nil ? 7 : 6), (plain, 2)] {
                let one = try list.map { try git.diff(directory, path: $0, from: before, to: to) }
                _ = commands()
                let batch = try counted.diffs(directory, paths: list, from: before, to: to)
                let used = commands().count
                XCTAssertEqual(batch, one, "each file exactly as read alone (to: \(to ?? "now"))")
                XCTAssertEqual(used, expected, "before: \(list.count) git processes, after: \(used)")
            }
        }
        XCTAssertEqual(try git.diffs(directory, paths: ["edit.txt"], from: before, to: after),
                       [try git.diff(directory, path: "edit.txt", from: before, to: after)])
    }

    func testAFolderAndAFileInsideItBothGetTheirDiff() throws {
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try write("sub/a.txt", "one\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "sub"], in: repo.path)
        try write("sub/a.txt", "two\n")
        let diffs = try git.diffs(repo.path, paths: ["sub", "sub/a.txt"], from: "HEAD", to: nil)
        XCTAssertEqual(diffs, [try git.diff(repo.path, path: "sub", from: "HEAD", to: nil),
                               try git.diff(repo.path, path: "sub/a.txt", from: "HEAD", to: nil)])
        XCTAssertFalse(diffs[0].isEmpty, "the folder's diff holds its file's change")
    }

    func testRelativeDiffsInConfigStillPlaceEachFile() throws {
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("sub/sub"), withIntermediateDirectories: true)
        try write("a.txt", "one\n")
        try write("sub/a.txt", "one\n")
        try write("sub/sub/a.txt", "one\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "subs"], in: repo.path)
        try write("sub/a.txt", "sub\n")
        try write("sub/sub/a.txt", "subsub\n")
        try git.run(["config", "diff.relative", "true"], in: repo.path)
        let folder = repo.appendingPathComponent("sub").path
        let diffs = try git.diffs(folder, paths: ["a.txt", "sub/a.txt"], from: "HEAD", to: nil)
        XCTAssertEqual(diffs, [try git.diff(folder, path: "a.txt", from: "HEAD", to: nil),
                               try git.diff(folder, path: "sub/a.txt", from: "HEAD", to: nil)])
        XCTAssertTrue(diffs[0].contains("+sub\n") && !diffs[0].contains("+subsub"), "a.txt from sub is sub/a.txt, never sub/sub/a.txt")
        XCTAssertTrue(diffs[1].contains("+subsub"))
    }

    func testAnExternalDiffHelperDoesNotEmptyTheBatch() throws {
        try write("b.txt", "one\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "b"], in: repo.path)
        try write("a.txt", "changed\n")
        try write("b.txt", "changed\n")
        let helper = scratch.appendingPathComponent("helper.sh")
        try "#!/bin/sh\necho \"helper says $1 changed\"\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        try git.run(["config", "diff.external", helper.path], in: repo.path)
        let diffs = try git.diffs(repo.path, paths: ["a.txt", "b.txt"], from: "HEAD", to: nil)
        XCTAssertEqual(diffs, [try git.diff(repo.path, path: "a.txt", from: "HEAD", to: nil),
                               try git.diff(repo.path, path: "b.txt", from: "HEAD", to: nil)])
        XCTAssertTrue(diffs.allSatisfy { $0.contains("+changed") }, "git's own patch, never the helper's text or nothing")
        // Output that is not git's patch places nothing.
        XCTAssertEqual(GitService.placeDiffSections("helper says a.txt changed\n", paths: ["a.txt", "b.txt"]), [nil, nil])
    }

    func testPlacingDiffSections() {
        let batch = "diff --git a/a b/a\nindex 1..2\n-x\n+y\ndiff --git a/b b/b\n-1\n+2\n"
        XCTAssertEqual(GitService.diffSections(batch).map(\.header), ["diff --git a/a b/a", "diff --git a/b b/b"])
        XCTAssertEqual(GitService.diffSections(batch).map(\.body).joined(), batch, "every byte kept")
        let crlf = "diff --git a/a b/a\r\n-x\r\n+y\r\ndiff --git a/b b/b\n-1\n+2\n"
        XCTAssertEqual(GitService.diffSections(crlf).map(\.header), ["diff --git a/a b/a", "diff --git a/b b/b"],
                       "a CRLF line ends where a LF line does")
        XCTAssertEqual(GitService.diffSections(crlf).map(\.body).joined(), crlf)
        XCTAssertEqual(GitService.placeDiffSections(batch, paths: ["b", "a", "c", nil]),
                       ["diff --git a/b b/b\n-1\n+2\n", "diff --git a/a b/a\nindex 1..2\n-x\n+y\n", "", nil])
        // A section nobody claims (a folder asked for): what has none is read on its own.
        XCTAssertEqual(GitService.placeDiffSections(batch, paths: ["a", "dir"]), ["diff --git a/a b/a\nindex 1..2\n-x\n+y\n", nil])
        // A folder (or wildcard) whose sections another path claimed is not empty: it is read on its own.
        let nested = "diff --git a/sub/a.txt b/sub/a.txt\n-x\n+y\n"
        XCTAssertEqual(GitService.placeDiffSections(nested, paths: ["sub", "sub/a.txt"]), [nil, nested])
        XCTAssertEqual(GitService.placeDiffSections(nested, paths: ["sub/*.txt", "sub/a.txt"]), [nil, nested])
        XCTAssertEqual(GitService.placeDiffSections(nested, paths: [":(glob)sub/**", "sub/a.txt"]), [nil, nested])
        XCTAssertEqual(GitService.placeDiffSections(nested, paths: ["other", "sub/a.txt"]), ["", nested], "an unrelated path still is")
        XCTAssertEqual(GitService.repositoryPath("x/../y.txt", directory: "/r/sub", toplevel: "/r", prefix: "sub/"), "sub/y.txt")
        XCTAssertEqual(GitService.repositoryPath("/r/sub/z", directory: "/r/sub", toplevel: "/r", prefix: "sub/"), "sub/z")
        XCTAssertEqual(GitService.repositoryPath("/link/sub/z", directory: "/link/sub", toplevel: "/r", prefix: "sub/"), "sub/z")
        XCTAssertNil(GitService.repositoryPath("../../out", directory: "/r/sub", toplevel: "/r", prefix: "sub/"))
        XCTAssertNil(GitService.repositoryPath("/elsewhere/z", directory: "/r/sub", toplevel: "/r", prefix: "sub/"))
    }

    // MARK: Branch point

    func testABranchPointFromAFailedLookupIsNotKept() throws {
        // A git that fails `rev-list` (after `-C <folder>`) while the flag file is there.
        let flag = scratch.appendingPathComponent("fail-rev-list")
        let flaky = scratch.appendingPathComponent("flaky-git")
        try "#!/bin/sh\nif [ \"$3\" = rev-list ] && [ -e '\(flag.path)' ]; then exit 1; fi\nexec '\(git.executable)' \"$@\"\n"
            .write(to: flaky, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: flaky.path)
        let service = GitService(executable: flaky.path)
        let fork = try resolve("HEAD")
        try git.run(["switch", "-q", "-c", "merged-feature"], in: repo.path)
        try write("g.txt", "flaky \(UUID().uuidString)\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "g"], in: repo.path)
        let tip = try resolve("HEAD")
        try git.run(["switch", "-q", "main"], in: repo.path)
        try write("m2.txt", "m2\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "m2"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "--no-ff", "--no-edit", "merged-feature"], in: repo.path)
        try git.run(["switch", "-q", "merged-feature"], in: repo.path)
        FileManager.default.createFile(atPath: flag.path, contents: Data())
        XCTAssertEqual(service.branchPoint(repo.path, base: "main"), tip, "the lookup failed: the tip stands in for now")
        try FileManager.default.removeItem(at: flag)
        XCTAssertEqual(service.branchPoint(repo.path, base: "main"), fork, "git answers again: worked out, not the kept stand-in")
    }

    func testBranchPointIsNotKeptInAShallowRepository() throws {
        XCTAssertEqual(BranchPointCache.parseBase("false\nabc\n")?.commit, "abc")
        XCTAssertEqual(BranchPointCache.parseBase("true\nabc\n")?.shallow, true)
        XCTAssertNil(BranchPointCache.parseBase("false\n"), "no such base")

        // O, then H on a branch off it, merged into main as M (first parent O). A shallow clone cuts H's parent off, so
        // H counts as a root; once the history is fetched the branch point is O. A kept answer would stay H.
        let origin = try resolve("HEAD")
        try git.run(["switch", "-q", "-c", "shallow-feature"], in: repo.path)
        try write("h.txt", "shallow \(UUID().uuidString)\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "h"], in: repo.path)
        let tip = try resolve("HEAD")
        try git.run(["switch", "-q", "main"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "--no-ff", "--no-edit", "shallow-feature"], in: repo.path)
        let clone = scratch.appendingPathComponent("clone")
        try git.run(["clone", "-q", "--depth", "1", "--branch", "shallow-feature", "file://" + repo.path, clone.path], in: scratch.path)
        try git.run(["fetch", "-q", "--depth", "2", "origin", "main:refs/remotes/origin/main"], in: clone.path)
        XCTAssertEqual(git.branchPoint(clone.path, base: "origin/main"), tip, "shallow: H is a root")
        try git.run(["fetch", "-q", "--unshallow", "origin", "main:refs/remotes/origin/main"], in: clone.path)
        XCTAssertEqual(git.branchPoint(clone.path, base: "origin/main"), origin, "deepened: where H left main")
    }

    func testBranchPointIsKeptUntilARefMoves() throws {
        try git.run(["switch", "-q", "-c", "feature"], in: repo.path)
        try write("f.txt", "f\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "f"], in: repo.path)
        let fork = try resolve("main")
        _ = commands()

        XCTAssertEqual(counted.branchPoint(repo.path, base: "main"), fork)
        let first = commands().count
        XCTAssertEqual(counted.branchPoint(repo.path, base: "main"), fork)
        let again = commands().count
        XCTAssertEqual(again, 2, "only HEAD and the base are looked up (worked out with \(first) processes)")
        XCTAssertLessThan(again, first)

        // The base moves: worked out again.
        try git.run(["switch", "-q", "main"], in: repo.path)
        try write("m.txt", "m\n")
        try git.run(["add", "-A"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "m"], in: repo.path)
        try git.run(["-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "--no-ff", "--no-edit", "feature"], in: repo.path)
        try git.run(["switch", "-q", "feature"], in: repo.path)
        _ = commands()
        XCTAssertEqual(counted.branchPoint(repo.path, base: "main"), fork, "merged: still where the branch left main")
        XCTAssertGreaterThan(commands().count, 2)
        XCTAssertNil(counted.branchPoint(repo.path, base: "no-such-branch"))
    }

    // MARK: Remote URL

    func testRemoteURLIsKeptUntilTheConfigChanges() throws {
        let system = git.systemConfigFiles()
        guard let system, let files = RemoteURLCache.configFiles(for: repo.path, system: system), !RemoteURLCache.includesOtherFiles(files),
              RemoteURLCache.signature(for: repo.path, system: system) != nil else {
            throw XCTSkip("this Mac's git config includes other files or git is redirected: nothing is kept")
        }
        XCTAssertNil(counted.remoteURL(repo.path), "no remote yet")
        try git.run(["remote", "add", "origin", "https://github.com/a/one.git"], in: repo.path)
        _ = commands()
        XCTAssertEqual(counted.remoteURL(repo.path), "https://github.com/a/one.git")
        XCTAssertEqual(counted.remoteURL(repo.path), "https://github.com/a/one.git")
        let sub = repo.appendingPathComponent("deep/er")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        XCTAssertEqual(counted.remoteURL(sub.path), "https://github.com/a/one.git")
        XCTAssertEqual(counted.remoteURL(sub.path), "https://github.com/a/one.git")
        XCTAssertEqual(commands().count, 2, "before: 4 git processes, after: one per folder")

        try git.run(["remote", "set-url", "origin", "https://github.com/a/two.git"], in: repo.path)
        XCTAssertEqual(counted.remoteURL(repo.path), "https://github.com/a/two.git", "the config changed: asked again")
        XCTAssertEqual(counted.remoteURL(sub.path), "https://github.com/a/two.git")
    }

    func testConfigFilesOfAWorktree() throws {
        try git.run(["worktree", "add", "-q", "-b", "side", scratch.appendingPathComponent("side").path], in: repo.path)
        let files = try XCTUnwrap(RemoteURLCache.configFiles(for: scratch.appendingPathComponent("side").path, system: ["/p/etc/gitconfig"], home: "/h"))
        let common = try XCTUnwrap(RemoteURLCache.configFiles(for: repo.path, system: ["/p/etc/gitconfig"], home: "/h"))
        XCTAssertEqual(URL(fileURLWithPath: files[0]).resolvingSymlinksInPath(), URL(fileURLWithPath: common[0]).resolvingSymlinksInPath(),
                       "a worktree reads the repository's config")
        XCTAssertTrue(files[1].hasSuffix("/worktrees/side/config.worktree"))
        XCTAssertEqual(Array(files.suffix(3)), ["/h/.gitconfig", "/h/.config/git/config", "/p/etc/gitconfig"])
        XCTAssertNil(RemoteURLCache.configFiles(for: "/", system: []))
        XCTAssertNil(RemoteURLCache.signature(for: repo.path, system: [], environment: ["GIT_DIR": "/x"]), "git is pointed elsewhere")
        XCTAssertNil(RemoteURLCache.signature(for: repo.path, system: nil, environment: [:]), "the system files are unknown")
    }

    func testTheSystemConfigIsTheOneTheSelectedGitReads() {
        // Homebrew's git: its prefix's file, there or not.
        XCTAssertEqual(RemoteURLCache.systemFiles(system: "file:/opt/homebrew/etc/gitconfig\tcredential.helper=osxkeychain\n", scoped: ""),
                       ["/opt/homebrew/etc/gitconfig"])
        XCTAssertEqual(RemoteURLCache.systemFiles(system: "fatal: unable to read config file '/usr/local/etc/gitconfig': No such file or directory\n",
                                                  scoped: ""), ["/usr/local/etc/gitconfig"])
        // Apple's git: /etc/gitconfig, and Xcode's own file it reads besides.
        let scoped = "unknown\tfile:/Applications/Xcode.app/Contents/Developer/usr/share/git-core/gitconfig\tcredential.helper=osxkeychain\n"
            + "global\tfile:/Users/me/.gitconfig\tuser.name=Me\n"
        XCTAssertEqual(RemoteURLCache.systemFiles(system: "fatal: unable to read config file '/etc/gitconfig': No such file or directory", scoped: scoped),
                       ["/etc/gitconfig", "/Applications/Xcode.app/Contents/Developer/usr/share/git-core/gitconfig"])
        XCTAssertNil(RemoteURLCache.systemFiles(system: "", scoped: scoped), "an empty system file names nothing: not kept")
    }

    func testASymlinkedConfigCountsWithItsTarget() throws {
        let home = scratch.appendingPathComponent("home")
        let dotfiles = scratch.appendingPathComponent("dotfiles")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("gitconfig")
        try "[user]\n\tname = A\n".write(to: target, atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(".gitconfig").path, withDestinationPath: target.path)
        let before = try XCTUnwrap(RemoteURLCache.signature(for: repo.path, system: [], environment: [:], home: home.path))
        XCTAssertEqual(RemoteURLCache.signature(for: repo.path, system: [], environment: [:], home: home.path), before, "unchanged: kept")
        let handle = try FileHandle(forWritingTo: target)
        handle.seekToEndOfFile()
        handle.write(Data("[url \"https://mirror/\"]\n\tinsteadOf = https://github.com/\n".utf8))
        try handle.close()
        XCTAssertNotEqual(RemoteURLCache.signature(for: repo.path, system: [], environment: [:], home: home.path), before,
                          "the link's target changed in place")
    }
}
