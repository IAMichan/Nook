import AppKit
import Combine
import Foundation

/// Agents at work in other sessions cost the session you read little: their git status, context use, sub-agents and
/// activity time. Many views read the workspace through `AppModel`, which redraws them only when a session's status
/// changes; making the workspace `@Observable` per property had them follow every change instead (8-16 → 90-115 ms of
/// the main thread per change, activity 7 → 27-41 ms, three runs each, Debug). Open-session views instead observe
/// `WorkspaceManager.sessionChanges(for:)`, which only notifies the affected session and its family.
final class OtherSessionsStayCheap: Scenario {
    /// Main thread time per change in another session, beyond what the same wait costs without one, at most: a share of
    /// the main thread time it took to open the session in the same run, so the budget holds on any Mac.
    static let perChangeShare = 0.03
    static let changes = 20

    func testOtherSessionsStayCheap() throws {
        try scenario("Changes in other sessions do not redraw the session you read") { nook, screen, app in
            let project = try nook.project("demo", files: ["Sources/Math.swift": "enum Math {}\n"])
            let other = try nook.session(project: project, title: "Elsewhere", messages: ["Give me a short tour"])
            let session = try nook.session(project: project, title: "Short tour", messages: ["Give me a short tour"])
            let openStart = Self.mainThreadSeconds()
            try nook.open(session)
            try expect(screen.text("Give me a short tour").first).toBeVisible()
            screen.settle(1.0)
            let openCPU = Self.mainThreadSeconds() - openStart
            self.log(String(format: "opening the session: %.0f ms main thread", openCPU * 1000))
            let workspace = nook.app.workspace

            // The same waits without a change: what the harness itself costs.
            let idleStart = Self.mainThreadSeconds()
            for _ in 0..<Self.changes { screen.settle(0.3) }
            let idleCPU = Self.mainThreadSeconds() - idleStart

            // Watch the open session's own change stream: unrelated sessions must never trigger it.
            var openSessionNotifications = 0
            let openSub = workspace.sessionChanges(for: session.id).objectWillChange.sink {
                openSessionNotifications += 1
            }
            defer { openSub.cancel() }

            // What a streaming agent elsewhere changes besides its timeline: git after a tool ran, its context use, its
            // sub-agents.
            let changesStart = Self.mainThreadSeconds()
            for step in 0..<Self.changes {
                workspace.git[other.id] = GitSnapshot(status: nil, divergence: nil, error: nil, updated: Date(), loading: step % 2 == 0)
                workspace.contextBreakdownMissing[other.id] = step
                if step % 2 == 0 { workspace.subagentsWorking.insert(other.id) } else { workspace.subagentsWorking.remove(other.id) }
                screen.settle(0.3)
            }
            let changesCPU = Self.mainThreadSeconds() - changesStart
            let perChange = max(0, changesCPU - idleCPU) / Double(Self.changes)
            let notificationsDuringChanges = openSessionNotifications
            self.log(String(format: "%d changes elsewhere: %.0f ms main thread, %.0f ms without them, %.1f ms per change (%d open-session notifications)",
                            Self.changes, changesCPU * 1000, idleCPU * 1000, perChange * 1000, notificationsDuringChanges))

            // Its activity time, as the session list takes it in once a second while it streams (`flushQuietChanges`):
            // the list shows it, so the list may redraw, while the open session's own change stream stays silent.
            let activityStart = Self.mainThreadSeconds()
            for _ in 0..<Self.changes {
                workspace.noteQuietActivity(other.id, at: Date())
                workspace.flushQuietChanges()
                screen.settle(0.3)
            }
            let activityCPU = Self.mainThreadSeconds() - activityStart
            let notificationsDuringActivity = openSessionNotifications - notificationsDuringChanges
            self.log(String(format: "%d activity updates elsewhere: %.1f ms per update (%d open-session notifications)",
                            Self.changes, max(0, activityCPU - idleCPU) / Double(Self.changes) * 1000, notificationsDuringActivity))

            // A change on the open session itself still reaches its views.
            let beforeOwnChange = openSessionNotifications
            workspace.git[session.id] = GitSnapshot(status: nil, divergence: nil, error: nil, updated: Date(), loading: true)
            let ownChangeNotified = openSessionNotifications > beforeOwnChange

            try expect(screen.text("Give me a short tour").first).toBeVisible()
            try app.screenshot("after-changes")
            if notificationsDuringChanges > 0 {
                throw ScenarioFailure.assertion("changes in another session fired the open session's SessionChanges \(notificationsDuringChanges) times (expected 0)")
            }
            if notificationsDuringActivity > 0 {
                throw ScenarioFailure.assertion("activity flushes in another session fired the open session's SessionChanges \(notificationsDuringActivity) times (expected 0)")
            }
            if !ownChangeNotified {
                throw ScenarioFailure.assertion("a git update on the open session itself did not fire its SessionChanges")
            }
            let budget = openCPU * Self.perChangeShare
            if perChange > budget {
                throw ScenarioFailure.assertion(String(format: "each change in another session cost the main thread %.1f ms (budget %.1f ms, %.0f%% of opening the session)",
                                                       perChange * 1000, budget * 1000, Self.perChangeShare * 100))
            }
        }
    }

    /// CPU time the main thread (this test's thread) used so far.
    private static func mainThreadSeconds() -> Double {
        var spec = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
        return Double(spec.tv_sec) + Double(spec.tv_nsec) / 1e9
    }
}
