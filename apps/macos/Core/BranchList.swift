import Foundation

/// Which branches a branch picker draws. A repository with a thousand branches would otherwise build a thousand rows
/// (and measure them all) before the panel opens, which froze Nook for seconds; the search finds the rest.
enum BranchList {
    /// The most rows a picker draws.
    static let rowLimit = 60

    /// The branches that contain `query` (any case), in their order.
    static func matches(_ branches: [String], query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        return needle.isEmpty ? branches : branches.filter { $0.lowercased().contains(needle) }
    }

    /// The first `rowLimit` matches, with the chosen branch kept in the list when it falls past them.
    static func visible(_ matches: [String], selected: String) -> [String] {
        guard matches.count > rowLimit else { return matches }
        var shown = Array(matches.prefix(rowLimit))
        if !selected.isEmpty, !shown.contains(selected), matches.contains(selected) {
            shown[rowLimit - 1] = selected
        }
        return shown
    }
}
