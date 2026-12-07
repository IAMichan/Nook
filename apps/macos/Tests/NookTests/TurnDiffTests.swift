import XCTest

final class TurnDiffTests: XCTestCase {
    func testAnEditBecomesOneHunkWithContext() {
        let old = "a\nb\nc\nd\ne\nf\ng"
        let new = "a\nb\nc\nd\nE\nf\ng"
        XCTAssertEqual(EditPatch.hunk(old, new), "@@ -2,6 +2,6 @@\n b\n c\n d\n-e\n+E\n f\n g")
        XCTAssertEqual(EditPatch.hunk("same", "same"), "")
    }

    func testAWrittenFileIsAllAdded() {
        XCTAssertEqual(EditPatch.make(tool: "Write", input: ["content": "x\ny\n"]), "@@ -0,0 +1,2 @@\n+x\n+y")
        XCTAssertNil(EditPatch.make(tool: "Bash", input: ["command": "ls"]))
    }

    func testACodexPatchSplitsPerFile() {
        let patch = """
        *** Begin Patch
        *** Update File: src/a.ts
        @@
        -old
        +new
        *** Add File: src/b.ts
        +hello
        *** End Patch
        """
        let files = EditPatch.codexFiles(patch)
        XCTAssertEqual(files.map(\.path), ["src/a.ts", "src/b.ts"])
        XCTAssertEqual(files[1].patch, "@@ -0,0 +1,1 @@\n+hello")
        XCTAssertEqual(EditLines.of(patch: files[0].patch), EditLines(added: 1, removed: 1))
    }

    func testTurnsCollectTheirFilesAndTheCardGoesUnderTheLastAnswer() {
        let lines = [
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"Rename it"}}"#,
            #"{"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/p/A.swift","old_string":"let a = 1","new_string":"let b = 1"}},{"type":"tool_use","id":"t2","name":"Write","input":{"file_path":"/p/B.swift","content":"x\ny"}}]}}"#,
            #"{"type":"user","uuid":"r1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"},{"type":"tool_result","tool_use_id":"t2","content":"ok"}]}}"#,
            #"{"type":"assistant","uuid":"a2","message":{"role":"assistant","content":[{"type":"tool_use","id":"t3","name":"Edit","input":{"file_path":"/p/A.swift","old_string":"x","new_string":"y"}}]}}"#,
            #"{"type":"assistant","uuid":"a3","message":{"role":"assistant","content":[{"type":"text","text":"Done."}]}}"#,
            #"{"type":"user","uuid":"u2","message":{"role":"user","content":"Thanks"}}"#,
            #"{"type":"assistant","uuid":"a4","message":{"role":"assistant","content":[{"type":"text","text":"Sure."}]}}"#,
            #"{"type":"user","uuid":"u3","message":{"role":"user","content":"Now B"}}"#,
            #"{"type":"assistant","uuid":"a5","message":{"role":"assistant","content":[{"type":"tool_use","id":"t4","name":"Edit","input":{"file_path":"/p/B.swift","old_string":"y","new_string":"z"}}]}}"#
        ]
        let messages = AgentTranscript.jsonl(Data(lines.joined(separator: "\n").utf8))
        let turns = TurnDiff.collect(messages)
        XCTAssertEqual(turns.map(\.id), ["u1", "u3"], "a turn that changed nothing has no card")
        XCTAssertEqual(turns.map(\.number), [1, 3])
        XCTAssertEqual(turns[0].answerID, "a3-0")
        XCTAssertEqual(turns[0].files.map(\.path), ["/p/A.swift", "/p/B.swift"])
        XCTAssertEqual(turns[0].files[0].patches.count, 2)
        XCTAssertEqual(turns[0].lines, EditLines(added: 4, removed: 2))
        XCTAssertTrue(turns[0].files[0].diff.hasPrefix("diff --git a/p/A.swift b/p/A.swift\n@@ -1,1 +1,1 @@\n-let a = 1\n+let b = 1"))

        let tree = turns[0].tree(relativeTo: "/p").flatten(expanded: [])
        XCTAssertEqual(tree.map(\.path), ["A.swift", "B.swift"])
        XCTAssertEqual(tree.last?.kind, .added)
        XCTAssertEqual(turns[0].file("B.swift", relativeTo: "/p")?.path, "/p/B.swift")
        XCTAssertEqual(turns[0].file("p/B.swift", relativeTo: nil)?.path, "/p/B.swift", "the tree drops the leading slash")
        let session = TurnDiff.session(turns)
        XCTAssertEqual(session.files.map(\.path), ["/p/A.swift", "/p/B.swift"])
        XCTAssertEqual(session.files[1].patches.count, 2)
        XCTAssertEqual(UnifiedDiff.rows(TurnDiff.diff(session.files)).count(where: { $0.kind == .file }), 2)
    }

    func testAMessageSentWhileWorkingIsMarked() {
        let line = #"{"type":"attachment","uuid":"q1","attachment":{"type":"queued_command","prompt":"Also this","commandMode":"prompt","origin":{"kind":"human"}}}"#
        XCTAssertEqual(AgentTranscript.jsonl(Data(line.utf8)).first?.queued, true)
    }

    func testASessionNookRunsGetsItsTurnsFromTheTimeline() {
        let t0 = Date(timeIntervalSince1970: 0)
        let edit = #"{"file_path":"/p/A.swift","old_string":"a","new_string":"b"}"#
        let events = [
            RunEvent(kind: .user, text: "Change A", date: t0),
            RunEvent(kind: .tool, text: "Edit", tool: "Edit", detail: edit, state: .done, date: t0.addingTimeInterval(1)),
            RunEvent(kind: .fileChange, text: "", tool: "modified", detail: "/p/B.swift", date: t0.addingTimeInterval(2)),
            RunEvent(kind: .assistant, text: "Done", date: t0.addingTimeInterval(3)),
            RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(4)),
            RunEvent(kind: .user, text: "Explain", date: t0.addingTimeInterval(5)),
            RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(6)),
            RunEvent(kind: .user, text: "Still going", date: t0.addingTimeInterval(7)),
            RunEvent(kind: .tool, text: "Edit", tool: "Edit", detail: edit, state: .running, date: t0.addingTimeInterval(8)),
        ]
        let turns = TurnDiff.collect(events: events)
        XCTAssertEqual(turns.count, 1, "a turn without changes or still running has no card")
        XCTAssertEqual(turns[0].answerID, events[4].id.uuidString)
        XCTAssertEqual(turns[0].files.map(\.path), ["/p/A.swift", "/p/B.swift"])
        XCTAssertEqual(turns[0].files[1].patches, [])
        XCTAssertEqual(turns[0].start, t0)
        XCTAssertEqual(turns[0].counted(TurnLines(counts: ["B.swift": EditLines(added: 3, removed: 1)]), relativeTo: "/p").files[1].lines,
                       EditLines(added: 3, removed: 1))
        XCTAssertEqual(TurnDiff.session(turns).end, t0.addingTimeInterval(4))
        let all = TurnDiff.collect(events: events, keepEmpty: true)
        XCTAssertEqual(all.count, 2, "kept: the finished turn without an edit, not the one still running")
        XCTAssertTrue(all[1].isEmpty)
    }

    func testAWakeTurnAfterBackgroundWorkJoinsTheTurnBeforeIt() {
        let t0 = Date(timeIntervalSince1970: 0)
        let edit = #"{"file_path":"/p/A.swift","old_string":"a","new_string":"b"}"#
        var events = [
            RunEvent(kind: .user, text: "Change A", date: t0),
            RunEvent(kind: .tool, text: "Edit", tool: "Edit", detail: edit, state: .done, date: t0.addingTimeInterval(1)),
            RunEvent(kind: .assistant, text: "Waiting for the build", date: t0.addingTimeInterval(2)),
            RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(3)),
            RunEvent(kind: .system, text: "Background command done", tool: "wake", date: t0.addingTimeInterval(4)),
            RunEvent(kind: .assistant, text: "Still waiting", date: t0.addingTimeInterval(5)),
        ]
        // The wake turn is still at work: the card stays under the answer before it.
        var turns = TurnDiff.collect(events: events)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].answerID, events[3].id.uuidString)

        events.append(RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(6)))
        events.append(RunEvent(kind: .system, text: "Build done", tool: "wake", date: t0.addingTimeInterval(7)))
        events.append(RunEvent(kind: .assistant, text: "All done", date: t0.addingTimeInterval(8)))
        events.append(RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(9)))
        turns = TurnDiff.collect(events: events, keepEmpty: true)
        XCTAssertEqual(turns.count, 1, "the wake turns are the same piece of work")
        XCTAssertEqual(turns[0].id, events[0].id.uuidString)
        XCTAssertEqual(turns[0].answerID, events[9].id.uuidString, "the card goes under the last answer")
        XCTAssertEqual(turns[0].files.map(\.path), ["/p/A.swift"])
        XCTAssertEqual(turns[0].end, t0.addingTimeInterval(9))
    }

    func testWakeTurnStillAtWorkJoinsTheTurnForItsFinalAnswer() {
        let events = [
            RunEvent(kind: .user, text: "Review"),
            RunEvent(kind: .assistant, text: "The reviewers run"),
            RunEvent(kind: .result, text: ""),
            RunEvent(kind: .system, text: "Background work done", tool: "wake"),
            RunEvent(kind: .tool, text: "Bash", tool: "Bash", state: .running),
        ]
        // The answer above the wake line is not the end of the work: no footer and no turn's room under it.
        let turns = TurnDiff.answerTurns(events)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].map(\.id), events.map(\.id))
        XCTAssertEqual(TurnDiff.answerTurns(events + [RunEvent(kind: .user, text: "Next")]).count, 2)
    }

    func testACachedCollectGivesTheSameTurnsAndReadsAChangedTurnAgain() {
        let t0 = Date(timeIntervalSince1970: 0)
        let edit = #"{"file_path":"/p/A.swift","old_string":"a","new_string":"b"}"#
        var events = [
            RunEvent(kind: .user, text: "Change A", date: t0),
            RunEvent(kind: .tool, text: "Edit", tool: "Edit", detail: edit, state: .done, date: t0.addingTimeInterval(1)),
            RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(2)),
            RunEvent(kind: .user, text: "Again", date: t0.addingTimeInterval(3)),
            RunEvent(kind: .tool, text: "Edit", tool: "Edit", detail: edit, state: .running, date: t0.addingTimeInterval(4)),
        ]
        var cache = TurnDiffCache()
        XCTAssertEqual(TurnDiff.collect(events: events, keepEmpty: true, cache: &cache), TurnDiff.collect(events: events, keepEmpty: true))
        XCTAssertEqual(cache.entries.count, 1, "only the finished turn is kept")

        // The second turn finishes; the first is read from the cache and the result still matches a fresh read.
        events.append(RunEvent(kind: .result, text: "", date: t0.addingTimeInterval(5)))
        XCTAssertEqual(TurnDiff.collect(events: events, keepEmpty: true, cache: &cache), TurnDiff.collect(events: events, keepEmpty: true))
        XCTAssertEqual(cache.entries.count, 2)

        // An event of a finished turn changes (its edit failed): that turn is read again.
        events[1].state = .failed
        let again = TurnDiff.collect(events: events, keepEmpty: true, cache: &cache)
        XCTAssertEqual(again, TurnDiff.collect(events: events, keepEmpty: true))
        XCTAssertTrue(again[0].isEmpty)
    }

    func testGitAddsTheFilesATurnChangedWithoutAnEditTool() {
        let turn = TurnDiff(id: "t", number: 1, files: [TurnDiff.File(path: "/p/A.swift", lines: EditLines(added: 1, removed: 1)),
                                                         TurnDiff.File(path: "/elsewhere/settings.json")])
        let counts = ["A.swift": EditLines(added: 2, removed: 2), "Sub/B.swift": EditLines(added: 40, removed: 30)]

        let partial = turn.counted(TurnLines(counts: counts, complete: false), relativeTo: "/p")
        XCTAssertEqual(partial.files.map(\.path), ["/p/A.swift", "/elsewhere/settings.json"],
                       "without both snapshots git only counts the files the edits name")

        let complete = turn.counted(TurnLines(counts: counts, complete: true), relativeTo: "/p")
        XCTAssertEqual(complete.files.map(\.path), ["/p/A.swift", "/elsewhere/settings.json", "/p/Sub/B.swift"])
        XCTAssertEqual(complete.lines, EditLines(added: 42, removed: 32))
        XCTAssertFalse(TurnDiff(id: "e", number: 2).counted(TurnLines(counts: counts, complete: true), relativeTo: "/p").isEmpty,
                       "a turn that only ran commands gets its files from git")
    }

    /// Merging goes by the file's path, also after the files changed in another way (git's count adds files).
    func testMergingFindsEachFileByItsPath() {
        var turn = TurnDiff(id: "t", number: 1)
        for round in 0..<3 {
            for name in ["A", "B", "C"] {
                turn.merge(TurnDiff.File(path: "/p/\(name).swift", lines: EditLines(added: 1, removed: round)))
            }
        }
        XCTAssertEqual(turn.files.map(\.path), ["/p/A.swift", "/p/B.swift", "/p/C.swift"])
        XCTAssertEqual(turn.files.map(\.lines.added), [3, 3, 3])
        turn.files.insert(TurnDiff.File(path: "/p/Z.swift"), at: 0)
        turn.merge(TurnDiff.File(path: "/p/B.swift", lines: EditLines(added: 2, removed: 0)))
        turn.merge(TurnDiff.File(path: "/p/Z.swift", lines: EditLines(added: 5, removed: 0)))
        XCTAssertEqual(turn.files.map(\.path), ["/p/Z.swift", "/p/A.swift", "/p/B.swift", "/p/C.swift"])
        XCTAssertEqual(turn.files.map(\.lines.added), [5, 3, 5, 3])
        var same = TurnDiff(id: "t", number: 1)
        same.files = turn.files
        XCTAssertEqual(same, turn, "how the files were made does not make two turns different")
    }
}
