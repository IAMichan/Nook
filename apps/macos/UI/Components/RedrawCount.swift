import Foundation

/// How often the bodies of a few large views ran, by name, in a Debug build: scenarios read it to prove that a change
/// redraws only the views that show it (`AgentHookStaysCheap`). CPU time per change varies two to three times on a busy
/// Mac; a count does not. Nothing is counted in a Release build.
@MainActor
enum RedrawCount {
    private(set) static var counts: [String: Int] = [:]

    /// One run of the body of view `name`.
    static func note(_ name: String) {
        #if DEBUG
        counts[name, default: 0] += 1
        #endif
    }

    /// The runs of view `name` since `earlier` (an earlier copy of `counts`).
    static func since(_ earlier: [String: Int], _ name: String) -> Int {
        (counts[name] ?? 0) - (earlier[name] ?? 0)
    }
}
