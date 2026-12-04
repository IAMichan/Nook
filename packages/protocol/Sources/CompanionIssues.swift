import Foundation

// Issues on the phone (docs/COMPANION.md, "Issues"): the list the Mac shows under Agents › Issues, from every forge and
// tracker it reads (GitHub, GitLab, Gitea, Linear, Jira). The Mac reads them with its own tokens; the phone never holds
// one. Read-only: an issue opens on the web, and a session for it starts on the Mac. Foundation only, so it is tested on
// its own.

/// One issue in the phone's list.
struct IssueDigest: Codable, Equatable, Identifiable, Sendable {
    /// The issue's web address: what the phone opens.
    var url: String
    /// github, gitlab, gitea, linear or jira.
    var source: String
    /// "owner/name#12" or "ENG-42".
    var reference: String
    /// The repository, or the tracker's team or project ("ENG").
    var container: String
    var title: String
    /// open or closed.
    var state: String
    /// The tracker's own word for the state ("In Progress"); nil when it has none beyond open and closed.
    var status: String?
    var labels: [String]?
    var assignees: [String]?
    /// Why it is in your list: assigned, mentioned, created.
    var involvement: [String]
    /// When it last changed (seconds since 1970).
    var updated: Double?
    /// A session on the Mac works on it.
    var linked: Bool?

    var id: String { source + "|" + url.lowercased() }

    var isOpen: Bool { state == "open" }

    /// The most a list answer carries; the open ones and the newest go first.
    static let maxList = 80

    /// What a list answer keeps: open before closed, then the newest, at most `maxList`, each address once.
    static func trimmed(_ issues: [IssueDigest], limit: Int = maxList) -> [IssueDigest] {
        var seen = Set<String>()
        let unique = issues.filter { seen.insert($0.id).inserted }
        let order = unique.enumerated().sorted { a, b in
            if a.element.isOpen != b.element.isOpen { return a.element.isOpen }
            let left = a.element.updated ?? 0, right = b.element.updated ?? 0
            return left != right ? left > right : a.offset < b.offset
        }
        return order.prefix(limit).map(\.element)
    }
}
