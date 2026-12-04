import Foundation

/// Next and previous terminal (`terminal.next` / `terminal.previous`): the terminal `step` places from the current one
/// among the terminals on screen, round the ends. Foundation only, so the tests can use it.
enum TerminalCycle {
    /// The terminal to go to, or nil when there is nothing to cycle to (fewer than two terminals). A current terminal
    /// that is not among `ids` starts from the first (forward) or the last (backward).
    static func target<ID: Equatable>(from current: ID?, in ids: [ID], step: Int) -> ID? {
        guard ids.count > 1, step != 0 else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return step > 0 ? ids.first : ids.last }
        let count = ids.count
        return ids[((index + step) % count + count) % count]
    }
}
