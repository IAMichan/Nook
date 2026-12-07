import AppKit
import Foundation

/// Scrolling back down to the end of a long session while its agent works: the view stays at the end and follows the
/// agent from there. It used to reach the end and then jump back up by a chunk, so you could not stay at the end: each
/// time 16 of the working turn's rows moved into the lazy part of the conversation (until 2026-11-27 it had one), the
/// content shrank and grew back, and the scroll view's clip view kept the offset of the shrink, thousands of points up,
/// without SwiftUI reporting a move. It failed again on 2026-11-27 (783 pt up while hands off) before the lazy part was
/// removed (`ConversationRows`). With every row drawn in full, the rounds hold no more batches to wait for: a few do.
///
/// Then it stays at the end, hands off, until the agent is done and a moment after: the view stays at the end as the
/// turn folds, and glides down to the card that comes in under the answer. It moved 362 pt up there on CI (2026-12-05) when the fold landed before the view held
/// its end (`FinishGlide`).
///
/// It scrolls in trackpad strokes: each step goes through the app's event monitors first (where the conversation
/// learns of your step, `readingScroller`), with the window and the place under the pointer filled in, which an event
/// for a window that is not on screen lacks; then the step moves the clip view, as the scroll view takes no wheel event
/// in a window that is not on screen. A stroke posts the live-scroll notifications around its steps, so the scroll
/// phase is not idle during it, as with fingers on a trackpad.
final class LongSessionStaysAtEnd: Scenario {
    /// How far the view may stand from its end once it got there and still count as at it (`ScrollFrame.endMargin`).
    static let endMargin = 40.0
    static let rounds = 2
    /// How far the view may stand from its end as the agent finishes: the answer's footer and the turn's card under it
    /// (about 90 pt here), which come in before the view glides down to them (`FinishGlide`).
    static let finishLook = 160.0
    /// Seconds after the agent is done that its finish takes, the glide included.
    static let finishing = 3.0
    /// Seconds hands off at the end after each round.
    static let hold = 6.0

    func testLongSessionStaysAtEnd() throws {
        try scenario("Scrolling down to the end of a long working session stays at the end") { nook, screen, app in
            let project = try nook.project("demo", files: ["Sources/Math.swift": "enum Math { static func sum(a: Int) -> Int { a + 1 } }\n"])
            let prompts = (1...6).map { "Check and fix part \($0) of the project" }
            let session = try nook.session(project: project, title: "Long live work", messages: prompts, recording: "long-live-work")
            try nook.open(session)
            try expect(screen.text(prompts[5])).toBeVisible()
            screen.settle(1.0)
            // The last turn works for about a minute: hundreds of calls with large outputs.
            try nook.send(session, "Now the long job", wait: false)
            screen.settle(4.0)

            guard let scrollView = Self.conversation(in: screen.window?.contentView) else {
                throw ScenarioFailure.couldNotRun("the conversation's scroll view was not found")
            }
            let wheel = Wheel(window: screen.window, scrollView: scrollView)
            let trace = ClipMoveTrace(scrollView)
            defer { wheel.finish(); trace.stop() }
            self.log(String(format: "before scrolling: %.0f pt from the end of %.0f", Self.fromEnd(scrollView), Self.content(scrollView)))

            var worst = 0.0
            var worstWhen = ""
            // When the agent was done. For a moment after, the answer's footer and the turn's card come in under it with
            // the view still, and the view glides down to the new end (`FinishGlide`): off the end by that much for the
            // glide, never more, and at the end once it is over. It may finish during a round or after them.
            var doneAt: Date?
            var finishAway = 0.0
            var finishWhen = ""
            @MainActor func measure(_ when: @autoclosure () -> String) {
                if doneAt == nil, nook.app.workspace.run(session.id)?.status.isActive != true { doneAt = Date() }
                let away = Self.fromEnd(scrollView)
                if let doneAt, Date().timeIntervalSince(doneAt) < Self.finishing {
                    if away > finishAway {
                        finishAway = away
                        finishWhen = when() + String(format: ", %.1f s after the agent was done", -doneAt.timeIntervalSinceNow)
                    }
                } else if away > worst {
                    worst = away
                    worstWhen = when()
                }
            }
            for round in 1...Self.rounds {
                // Up a long way in a few strokes and a reader's pause, then down in strokes until the end and a stroke
                // past it, as a hand does on a trackpad.
                for _ in 0..<5 { wheel.stroke(steps: 12, deltaY: 40) }
                screen.settle(0.8)
                var reached = false
                var after = 0
                for _ in 0..<60 where after < 2 {
                    wheel.stroke(steps: 12, deltaY: -40) { step in
                        if reached { measure("round \(round), step \(step) of a stroke after reaching the end") }
                        else if Self.fromEnd(scrollView) <= 1 { reached = true }
                    }
                    if reached { after += 1 }
                }
                guard reached else {
                    throw ScenarioFailure.assertion("round \(round): scrolling down never reached the end "
                                                    + String(format: "(%.0f pt from it)", Self.fromEnd(scrollView)))
                }
                // Then hands off while the agent keeps working: the view stays at the end.
                trace.armed = true
                let end = Date().addingTimeInterval(Self.hold)
                while Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                    measure(String(format: "round %d, %.1f s after the last stroke", round, Self.hold - end.timeIntervalSinceNow))
                }
                trace.armed = false
                self.log(String(format: "round %d: at most %.0f pt from the end so far", round, worst))
            }
            // Then hands off at the end until the agent is done, if it is not yet, and through its finish.
            trace.armed = true
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                measure(doneAt == nil ? "while the agent worked on" : "hands off")
                if let doneAt, Date().timeIntervalSince(doneAt) > Self.finishing { break }
            }
            trace.armed = false
            guard doneAt != nil else { throw ScenarioFailure.couldNotRun("the long turn did not finish") }
            let finishEnd = Self.fromEnd(scrollView)
            self.log(String(format: "as the agent finished: at most %.0f pt from the end%@; %.0f pt after it", finishAway,
                            finishWhen.isEmpty ? "" : " (" + finishWhen + ")", finishEnd))
            try app.screenshot("at-end")
            // Who moved the view while your hands were off, when it left the end.
            if worst > Self.endMargin || finishAway > Self.finishLook || finishEnd > 1 { for line in trace.report().prefix(15) { self.log(line) } }

            if worst > Self.endMargin {
                throw ScenarioFailure.assertion(String(format: "after scrolling down to the end the view moved %.0f pt back up (%@)",
                                                       worst, worstWhen))
            }
            if finishAway > Self.finishLook {
                throw ScenarioFailure.assertion(String(format: "when the agent was done the view stood %.0f pt above its end (%@)", finishAway, finishWhen))
            }
            if finishEnd > 1 {
                throw ScenarioFailure.assertion(String(format: "the view stood %.0f pt above the end 3 s after the agent was done", finishEnd))
            }
        }
    }

    /// How far the view stands above the end of its content.
    private static func fromEnd(_ scrollView: NSScrollView) -> Double {
        let clip = scrollView.contentView
        let end = content(scrollView) + Double(clip.contentInsets.bottom) - Double(clip.bounds.height)
        return max(0, end - Double(clip.bounds.origin.y))
    }

    private static func content(_ scrollView: NSScrollView) -> Double { Double(scrollView.documentView?.frame.height ?? 0) }

    /// The scroll view with the tallest content: the conversation.
    private static func conversation(in root: NSView?) -> NSScrollView? {
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = scroll }
            view.subviews.forEach(visit)
        }
        root.map(visit)
        return best
    }
}
